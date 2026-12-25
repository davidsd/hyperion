{-# LANGUAGE ApplicativeDo       #-}
{-# LANGUAGE LambdaCase          #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings   #-}

module Hyperion.Main where

import Control.Monad             (unless)
import Control.Monad.Catch       (SomeException, try)
import Data.Aeson                ((.=))
import Data.Maybe                (isJust)
import GHC.IO.Encoding           (setLocaleEncoding)
import Hyperion.Cluster          (Cluster, ClusterEnv (..), ProgramInfo (..),
                                  newClusterEnv, runCluster,
                                  runDBWithProgramInfo)
import Hyperion.Command          (Worker (..), debugLogArg, workerOpts)
import Hyperion.Config           (HyperionConfig (..),
                                  HyperionStaticConfig (..))
import Hyperion.Database         qualified as DB
import Hyperion.Log              qualified as Log
import Hyperion.OsPath           ((<.>))
import Hyperion.OsString         (toString)
import Hyperion.Remote           (runProcessLocalWithRT)
import Hyperion.Server           (newServerState, withHyperionServer)
import Hyperion.Slurm.Budget     (BudgetLimit, budgetLimit, inCoreHours,
                                  limitAmount, withBudget, zeroBudget)
import Hyperion.Util             (getMemoryFields)
import Hyperion.Worker           (WorkerEnd (..), initWorkerRemoteTable,
                                  runWorker, serviceNodeId)
import Network.BSD               (getHostName)
import Options.Applicative
import System.Directory.OsPath   (removeFile)
import System.Environment        (getEnvironment)
import System.Exit               (exitFailure)
import System.IO                 (hSetEncoding, stderr, stdout, utf8)
import System.Posix.Process      (getProcessID)
import System.Posix.Signals      (Handler (..), installHandler, raiseSignal,
                                  sigINT, sigTERM)
import Text.Read                 (readMaybe)

-- | The type for command-line options to 'hyperionMain'. Here @a@ is
-- the type for program-specific options.  In practice we want @a@ to
-- be an instance of 'Show'
data HyperionOpts a =
    HyperionMaster Log.Level BudgetLimit a
                          -- ^ Constructor for the case of a master
                          -- process, holds the lowest level that it and
                          -- its workers log, the limit on the cost of
                          -- the jobs it submits and program-specific
                          -- options
  | HyperionWorker Worker -- ^ Constructor for the case of a worker
                          -- process, holds 'Worker' which is parsed
                          -- by 'workerOpts'


-- | Main command-line option parser for 'hyperionMain'.  Returns a
-- 'Parser' that supports commands "worker" and "master", and uses
-- 'workerOpts' or the supplied parser, respectively, to parse the
-- remaining options
hyperionOpts
  :: Parser a -- ^ 'Parser' for program-specific options
  -> Parser (HyperionOpts a)
hyperionOpts programOpts = subparser $ mconcat
  [ command "worker" $
    info (helper <*> (HyperionWorker <$> workerOpts)) $
    progDesc "Run a worker process. Usually this is run automatically."
  , command "master" $
    info (helper <*> (HyperionMaster <$> logThreshold <*> limit <*> programOpts)) $
    progDesc "Run a master process"
  ]
  where
    logThreshold = flag Log.Info Log.Debug $
      long (toString debugLogArg)
      <> help "Also log what is only of use when looking for a fault, such as each request to \
              \a service and each worker's environment, here and in every worker. The logs \
              \become about ten times larger."
    limit = option (eitherReader readLimit) $
      long "core-hours" <> metavar "NUMBER" <> value zeroBudget
      <> help "The budget for the Slurm jobs this program submits, in core-hours. The \
              \default is 0: the program can submit no job. A job that has not ended \
              \counts at its time limit, so \
              \this also limits how many jobs are out at once. A job that does not fit \
              \waits for the jobs that are out; if they leave no room, the program stops \
              \with an error. Nothing is cancelled. A job is let in by the CPUs it asks \
              \for and then counted as Slurm bills it, in units of what its partition \
              \bills for one CPU: where Slurm bills more than was \
              \asked for, the jobs can cost more than the budget, by that ratio at most."
    readLimit number = maybe
      (Left ("a number of core-hours is needed, finite and not negative, not `" <> number <> "'"))
      Right
      (readMaybe number >>= budgetLimit)

-- | Same as 'hyperionOpts' but with added @--help@ option and wrapped
-- into 'ParserInfo' (by adding program description).  This now can be
-- used in 'execParser' from "Options.Applicative".
opts :: Parser a -> ParserInfo (HyperionOpts a)
opts programOpts = info (helper <*> hyperionOpts programOpts) fullDesc

-- | Run the action with standard output, standard error and new files in UTF-8,
-- whatever the environment says. A batch job often starts without a locale,
-- and then writing any character beyond ASCII to the log would be an error.
withUtf8 :: IO a -> IO a
withUtf8 action = do
  setLocaleEncoding utf8
  hSetEncoding stdout utf8
  hSetEncoding stderr utf8
  action

-- | 'hyperionMain' produces an @'IO' ()@ action that runs @hyperion@ and can be
-- assigned to @main@. It performs the following actions
--
--  1. If command-line arguments start with command @master@ then
--
--      - Uses the supplied parser to parse the remaining options into type @a@
--      - Uses the supplied function to extract 'HyperionConfig' from @a@
--      - The data in 'HyperionConfig' is then used for all following actions
--      - Depending on 'HyperionConfig', extra actions may be performed, see 'newClusterEnv'.
--      - Starts a log in 'stderr', and then redirects it to a file
--      - Starts a hold server from "Hyperion.Server"
--      - Uses 'DB.setupKeyValTable' to setup a "Hyperion.Database.KeyValMap" in the program database
--      - Runs the supplied @'Cluster' ()@ action
--      - Cleans up the copy of the executable, if exists (see 'newClusterEnv').
--
--  2. If command-line arguments start with command @worker@ then
--
--      - Extracts 'Worker' from the rest of the command-line args.
--      - Logs 'ServiceId' of the worker and the system environment to worker log file.
--      - Runs @'runWorker' (...)@ that connects to the master and waits for a
--        'Hyperion.Remote.ShutDown' message, or for the master to be gone (see
--        'runWorker' for details).
--        While waiting, the master can run computations on the node. Low-level
--        functions for this are implemented in "Hyperion.Remote", and some
--        higher-level functions in "Hyperion.HasWorkers"
hyperionMain
  :: Show a
  => Parser a
  -> (a -> HyperionConfig)
  -> HyperionStaticConfig
  -> (a -> Cluster ())
  -> IO ()
hyperionMain programOpts mkHyperionConfig hyperionStaticConfig clusterProgram = withUtf8 $
  execParser (opts programOpts) >>= \case
  HyperionWorker worker -> do
    Log.setThreshold worker.workerLogThreshold
    Log.redirectToFile worker.workerLogFile
    Log.debug "Starting service" worker.workerService
    Log.debug "Environment" =<< getEnvironment
    let masterNodeId = serviceNodeId worker.workerService
    end <- runProcessLocalWithRT (hostNameStrategy hyperionStaticConfig)
      (initWorkerRemoteTable hyperionStaticConfig (Just masterNodeId))
      (runWorker worker.workerService)
    memoryFields <- getMemoryFields
    let reason = case end of
          ToldToShutDown -> "told to shut down"
          MasterGone why -> "the master is gone: " <> Log.showText why
    Log.event "Worker ended" (("reason" .= reason) : memoryFields)
    case end of
      ToldToShutDown -> pure ()
      -- A job that abandoned its computation is not to stand as
      -- completed in Slurm's records.
      MasterGone _   -> exitFailure
  HyperionMaster logThreshold limit args -> withBudget limit $ \budget -> do
    Log.setThreshold logThreshold
    let hyperionConfig = mkHyperionConfig args

    -- If we recieve a SIGTERM or SIGINT signal, log it once and
    -- re-raise it (causing the program to exit)
    let
      handleSignal name s = CatchOnce $ do
        Log.info "Received signal" (name :: String)
        raiseSignal s
    installHandler sigTERM (handleSignal "SIGTERM" sigTERM) Nothing
    installHandler sigINT  (handleSignal "SIGINT"  sigINT)  Nothing

    serverState <- newServerState
    withHyperionServer serverState $ \serverPort -> do
      (clusterEnv, hyperionExecutable) <-
        newClusterEnv hyperionConfig hyperionStaticConfig budget serverState serverPort

      let
        programInfo = clusterEnv.clusterProgramInfo
        masterLogFile = programInfo.programLogDir <.> "log"
      pid <- getProcessID
      let logMasterInfo = do
            Log.info "Program id" programInfo.programId
            Log.info "Process id" pid
            Log.info "Host" =<< getHostName
            Log.info "Program arguments" args
            Log.info "Using database" programInfo.programDatabase
            Log.info "Running server on port" serverPort
            Log.info "Budget for Slurm jobs, in core-hours" (inCoreHours (limitAmount limit))
      logMasterInfo
      Log.info "Logging to" masterLogFile
      Log.flush
      Log.redirectToFile masterLogFile
      logMasterInfo
      runDBWithProgramInfo programInfo DB.setupKeyValTable
      try (runCluster clusterEnv (clusterProgram args)) >>= \case
        Left (e :: SomeException) -> Log.throw e
        Right () -> do
          unless (isJust (hyperionCommand hyperionConfig)) $
            removeFile hyperionExecutable
          Log.info "Finished" programInfo.programId
    getMemoryFields >>= Log.event "Master ended"
