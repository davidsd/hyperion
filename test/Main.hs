{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase            #-}
{-# LANGUAGE OverloadedRecordDot   #-}
{-# LANGUAGE OverloadedStrings     #-}

module Main (main) where

import Control.Concurrent                         (threadDelay)
import Control.Concurrent.Async                   (Async, async, cancel,
                                                   forConcurrently_, poll, wait,
                                                   waitCatch, withAsync)
import Control.Concurrent.MVar                    (MVar, newEmptyMVar, putMVar,
                                                   takeMVar)
import Control.Distributed.Process                (DiedReason (..), Process)
import Control.Distributed.Process.Internal.Types (LocalProcessId (..),
                                                   NodeId (..), ProcessId (..),
                                                   SendPort (..),
                                                   SendPortId (..))
import Control.Distributed.Process.Node           qualified as Node
import Control.Exception                          (ErrorCall (..),
                                                   MaskingState (..), bracket_,
                                                   finally, getMaskingState,
                                                   throwIO, try)
import Control.Monad                              (forM_, forever, join,
                                                   replicateM_, unless, void,
                                                   when, (<=<))
import Control.Monad.Catch                        qualified as Catch
import Control.Monad.IO.Class                     (MonadIO, liftIO)
import Control.Monad.Reader                       (ReaderT, ask, asks,
                                                   runReaderT)
import Data.Aeson                                 ((.=))
import Data.Aeson                                 qualified as Aeson
import Data.Aeson.KeyMap                          qualified as KeyMap
import Data.Binary                                qualified as Binary
import Data.ByteString                            qualified as ByteString
import Data.IORef                                 (IORef, modifyIORef, newIORef,
                                                   readIORef, writeIORef)
import Data.List                                  (isInfixOf, isSuffixOf, sort)
import Data.Map.Strict                            qualified as Map
import Data.Maybe                                 (fromMaybe, isNothing)
import Data.Set                                   qualified as Set
import Data.Text                                  (Text)
import Data.Text                                  qualified as T
import Data.Text.Encoding                         qualified as T
import Data.Time.Clock.POSIX                      (posixSecondsToUTCTime)
import Data.Time.Format                           (defaultTimeLocale,
                                                   parseTimeM)
import Data.Time.LocalTime                        (ZonedTime)
import Database.SQLite.Simple                     qualified as Sql
import Hyperion.Cluster                           (HasProgramInfo (..),
                                                   ProgramInfo (..),
                                                   slurmWorkerLauncher,
                                                   withWorkerExecutable)
import Hyperion.ClusterProgram                    (ClusterProgram,
                                                   UnknownProgram (..),
                                                   clusterProgram, findProgram,
                                                   indexByName)
import Hyperion.ClusterProgram.Main               (clusterProgramsMain)
import Hyperion.CommandLine                       (CommandLine (..))
import Hyperion.Config                            (HyperionConfig (hyperionCommand),
                                                   HyperionStaticConfig (..),
                                                   defaultHyperionConfig,
                                                   defaultHyperionStaticConfig,
                                                   timeForJobWorkerToConnect)
import Hyperion.Database                          qualified as DB
import Hyperion.File                              (removeFileIfExists,
                                                   safeCopyFile, safeMoveFile)
import Hyperion.Job                               (NodeLauncherConfig (..),
                                                   poolLauncher,
                                                   withNodeLauncher,
                                                   workerLauncherWithRunCmd)
import Hyperion.Log                               qualified as Log
import Hyperion.Main                              (HyperionOpts (..),
                                                   hyperionOpts)
import Hyperion.OsPath                            (OsPath)
import Hyperion.OsString                          (OsString, fromString,
                                                   toString)
import Hyperion.Program                           (Command (..),
                                                   LaunchRetry (..),
                                                   MpiLauncher (..),
                                                   Processes (..), Program (..),
                                                   ProgramError (..))
import Hyperion.Program                           qualified as Program
import Hyperion.ProgramId                         (ProgramId (..))
import Hyperion.Remote                            (defaultHostNameStrategy,
                                                   runProcessLocal,
                                                   runProcessLocalWithRT)
import Hyperion.RunRecord                         (Code (..), Installation (..),
                                                   programDescription,
                                                   recordedCode)
import Hyperion.Server                            (HyperionServer (..),
                                                   ServerState, listCancels,
                                                   newServerState)
import Hyperion.ServiceId                         (ServiceId (..))
import Hyperion.Slurm.BillingWeights              (ScontrolError (..),
                                                   billingPerCpuIn,
                                                   parseBillingPerCpu,
                                                   unweighted)
import Hyperion.Slurm.Budget                      (Admission (..), Budget,
                                                   BudgetExhausted (..),
                                                   BudgetLimit,
                                                   CoreSeconds (..),
                                                   JobSize (..), Ledger (..),
                                                   UnknownJobs (..), admission,
                                                   committed, emptyLedger,
                                                   jobSize, limitAmount,
                                                   limitInCoreHours, newBudget,
                                                   readLedger, submitWithin,
                                                   updateLedger,
                                                   withBudgetEvery)
import Hyperion.Slurm.Command                     (CommandFailure (..),
                                                   runSlurmCommandWithin)
import Hyperion.Slurm.Environment                 (JobPeriod (..), getJobNodes,
                                                   jobPeriodFrom)
import Hyperion.Slurm.JobId                       (JobId (..), JobNumber (..))
import Hyperion.Slurm.Sacct                       (JobAccount (..),
                                                   JobState (..),
                                                   SacctError (..),
                                                   parseJobAccounts)
import Hyperion.Slurm.Sbatch                      (SbatchError (..),
                                                   SbatchOptions (..),
                                                   defaultSbatchOptions,
                                                   sbatchCommand,
                                                   sbatchOptionsParser)
import Hyperion.Slurm.Scancel                     (ScancelError (..), scancel)
import Hyperion.Step                              (NextStep (..),
                                                   StateUnchanged (..),
                                                   Step (..), runSteps)
import Hyperion.TokenPool                         (newTokenPool)
import Hyperion.Util                              (Attempts (..),
                                                   ConnectionAttempts (..),
                                                   retryRepeated, shellEsc)
import Hyperion.WorkDir                           (WorkDir (..),
                                                   WorkDirInUse (..),
                                                   withClaimedDir, withWorkDir)
import Hyperion.Worker                            (Service (..),
                                                   WorkerConnectionTimeout,
                                                   WorkerEnd (..),
                                                   WorkerLauncher (..),
                                                   initWorkerRemoteTable,
                                                   runWorker, serviceNodeId,
                                                   withRemoteRunProcess,
                                                   withWorker)
import Hyperion.WorkerCommand                     (WorkerArguments (..),
                                                   hyperionWorkerCommand)
import Hyperion.WorkerCpuPool                     (CommandTransport (..),
                                                   WorkerAddr (..), newPool)
import Network.Transport                          (EndPointAddress (..),
                                                   Transport, closeTransport)
import Network.Transport.TCP                      qualified as NT
import Options.Applicative                        (ParserResult (..),
                                                   defaultPrefs, execParserPure,
                                                   info)
import System.Directory                           (createDirectory,
                                                   doesDirectoryExist,
                                                   doesFileExist,
                                                   getPermissions,
                                                   removeDirectoryRecursive,
                                                   setOwnerExecutable,
                                                   setPermissions)
import System.Environment                         (getArgs, getEnv,
                                                   getExecutablePath, setEnv,
                                                   withArgs)
import System.Exit                                (ExitCode (..))
import System.FilePath                            (makeRelative, (</>))
import System.IO                                  (BufferMode (..), IOMode (..),
                                                   hFlush, hGetLine, hPutStrLn,
                                                   hSetBuffering, readFile',
                                                   stderr, stdout, withFile)
import System.IO.Temp                             (withSystemTempDirectory)
import System.Posix.Process                       (getProcessID)
import System.Posix.Signals                       (sigKILL, signalProcess)
import System.Process                             (CreateProcess (..),
                                                   StdStream (..), callProcess,
                                                   getPid, proc,
                                                   readCreateProcessWithExitCode, readProcess,
                                                   readProcessWithExitCode,
                                                   spawnProcess,
                                                   terminateProcess,
                                                   waitForProcess,
                                                   withCreateProcess)
import System.Timeout                             qualified as Timeout
import Test.Tasty                                 (DependencyType (..), Timeout,
                                                   defaultMain,
                                                   dependentTestGroup,
                                                   localOption, mkTimeout,
                                                   testGroup)
import Test.Tasty.HUnit                           (assertBool, assertFailure,
                                                   testCase, (@?=))

-- | A worker as a master would describe it: the given service id with a
-- port of the master for worker information, logging to the given file.
exampleWorker :: ServiceId -> OsPath -> WorkerArguments
exampleWorker serviceId logFile = MkWorkerArguments
  { logFile = logFile
  , logThreshold = Log.Info
  , service = MkService
      { serviceId      = serviceId
      , workerInfoPort = SendPort SendPortId
          { sendPortProcessId = ProcessId
              { processNodeId  = NodeId (EndPointAddress "exp-3-54.expanse.sdsc.edu:45201:0")
              , processLocalId = LocalProcessId { lpidUnique = 1817, lpidCounter = 225 }
              }
          , sendPortLocalId = 1
          }
      }
  }

-- | The command that runs the given worker.
testWorkerCommand :: WorkerArguments -> CommandLine
testWorkerCommand = hyperionWorkerCommand Nothing "/bin/bfss-exe"

-- | Parses the given arguments as hyperion's command line does.
parseWorker :: [String] -> IO WorkerArguments
parseWorker args =
  case execParserPure defaultPrefs (info (hyperionOpts (pure ())) mempty) args of
    Success (HyperionWorker worker) -> pure worker
    Success (HyperionMaster _ _ ()) -> assertFailure "parsed as a master"
    Failure failure                 -> assertFailure ("parse failed: " <> show failure)
    CompletionInvoked _             -> assertFailure "completion invoked"

-- | The arguments that the given program gets when @sh@ runs it with the
-- given arguments escaped by 'shellEsc'. The arguments must not contain
-- newlines; the program must be one written by 'writePrintArgs'.
argsAfterShell :: FilePath -> [OsString] -> IO [String]
argsAfterShell program args =
  lines <$> readProcess "sh" ["-c", toString (shellEsc (fromString program) args)] ""

-- | Arguments that a shell would change unless they are escaped. No newlines.
trickyArgs :: [OsString]
trickyArgs = ["a b", "it's", "$HOME", "`id`", "a\"b\\c", "%d", "", "--interleave=all"]

-- | Runs the action on a new directory whose path has a space.
withTestDir :: (FilePath -> IO a) -> IO a
withTestDir = withSystemTempDirectory "hyperion test"

-- | Writes an executable @sh@ script with the given lines.
writeScript :: FilePath -> [String] -> IO ()
writeScript path body = do
  writeFile path (unlines ("#!/bin/sh" : body))
  setPermissions path . setOwnerExecutable True =<< getPermissions path

-- | Writes, to the given directory, a program that prints its arguments, one
-- per line, and returns its path. The path has a space.
writePrintArgs :: FilePath -> IO FilePath
writePrintArgs dir = do
  let program = dir </> "print args"
  writeScript program ["printf '%s\\n' \"$@\""]
  pure program

-- | Runs the action with @PATH@ set to the given value.
withPath :: String -> IO a -> IO a
withPath path go = do
  oldPath <- getEnv "PATH"
  bracket_ (setEnv "PATH" path) (setEnv "PATH" oldPath) go

-- | Runs the action with a fake @sbatch@ first on @PATH@. The fake writes its
-- arguments, one per line, to @args@, its stdin to @script@, and some of its
-- environment to @environment@ in the given directory.
withFakeSbatch :: FilePath -> IO a -> IO a
withFakeSbatch dir go = do
  writeScript (dir </> "sbatch")
    [ "printf '%s\\n' \"$@\" > \"$(dirname \"$0\")/args\""
    , "env | grep '^SLURM_\\|^HYPERION_TEST_INHERITED' | sort > \"$(dirname \"$0\")/environment\""
    , "cat > \"$(dirname \"$0\")/script\""
    , "echo 'Submitted batch job 42'"
    ]
  path <- getEnv "PATH"
  withPath (dir <> ":" <> path) go

-- | Runs database actions on a new, empty database in a temporary directory.
withTestDatabase :: ReaderT DB.DatabaseConfig IO a -> IO a
withTestDatabase go = withTestDatabaseFile (const go)

-- | 'withTestDatabase', with the path of the database.
withTestDatabaseFile :: (FilePath -> ReaderT DB.DatabaseConfig IO a) -> IO a
withTestDatabaseFile go = withSystemTempDirectory "hyperion-test" $ \dir -> do
  let file = dir </> "test.sqlite"
  pool <- DB.newDefaultPool (fromString file)
  runReaderT (DB.setupKeyValTable >> go file) DB.DatabaseConfig
    { DB.dbPool      = pool
    , DB.dbProgramId = ProgramId "test"
    }

-- | What 'withWorkDir' needs of its environment.
data WorkDirEnv = MkWorkDirEnv DB.DatabaseConfig ProgramInfo

instance HasProgramInfo WorkDirEnv where
  toProgramInfo (MkWorkDirEnv _ programInfo) = programInfo

instance DB.HasDB WorkDirEnv where
  dbConfigLens f (MkWorkDirEnv dbConfig programInfo) =
    (`MkWorkDirEnv` programInfo) <$> f dbConfig

testMap :: DB.KeyValMap String String
testMap = DB.KeyValMap "test"

-- | Counts up to the given number, noting each number from which a step starts,
-- and stops with an error at the step from the last argument.
countTo :: MonadIO m => Int -> IORef [Int] -> Maybe Int -> Step m Int String
countTo end ran stopAt = MkStep $ \n ->
  if n >= end
    then Done ("at " <> show n)
    else Continue $ liftIO $ do
      modifyIORef ran (n :)
      if Just n == stopAt then throwIO (ErrorCall "stopped") else pure (n + 1)

countPersistent :: Step (ReaderT DB.DatabaseConfig IO) Int a -> ReaderT DB.DatabaseConfig IO a
countPersistent step =
  DB.memoizeWithMap counts (const (pure 0)) "count" >>= runSteps (DB.insert counts "count") step
  where
    counts :: DB.KeyValMap String Int
    counts = DB.KeyValMap "counts"

-- | Writes a row with a given time, as a program does whose clock is at that time.
insertAt :: String -> String -> String -> ReaderT DB.DatabaseConfig IO ()
insertAt time key val = DB.withConnection $ \conn -> Sql.execute conn
  "insert into hyperion_key_val (program_id, kv_map, key, val, created_at) values ('old', ?, ?, ?, ?)"
  (testMap, DB.JsonField key, DB.JsonField val, time)

-- | Runs the action with a stand-in @sacct@ first on @PATH@. It adds its
-- arguments, one call per line, to @sacct-calls@ in the given directory and
-- prints the lines last given to 'sacctSays', and ends with the exit code
-- last given to 'sacctExits', at first 0. Beside it is a stand-in
-- @scontrol@, which prints the lines last given to 'scontrolSays', at first
-- one partition without billing weights.
withFakeSacct :: FilePath -> IO a -> IO a
withFakeSacct dir go = do
  writeScript (dir </> "scontrol") [ "cat \"$(dirname \"$0\")/scontrol-output\"" ]
  scontrolSays dir ["PartitionName=main AllowGroups=ALL TRES=cpu=16,mem=40000M,node=1,billing=16"]
  writeScript (dir </> "sacct")
    [ "echo \"$*\" >> \"$(dirname \"$0\")/sacct-calls\""
    , "cat \"$(dirname \"$0\")/sacct-output\""
    , "exit \"$(cat \"$(dirname \"$0\")/sacct-exit\")\""
    ]
  sacctSays dir []
  sacctExits dir 0
  path <- getEnv "PATH"
  withPath (dir <> ":" <> path) go

sacctSays :: FilePath -> [String] -> IO ()
sacctSays dir = writeFile (dir </> "sacct-output") . unlines

scontrolSays :: FilePath -> [String] -> IO ()
scontrolSays dir = writeFile (dir </> "scontrol-output") . unlines

sacctExits :: FilePath -> Int -> IO ()
sacctExits dir = writeFile (dir </> "sacct-exit") . show

-- | Runs the action with a stand-in @scancel@ first on @PATH@, which writes
-- its arguments, one per line, to @cancelled@ in the given directory.
withFakeScancel :: FilePath -> IO a -> IO a
withFakeScancel dir go = do
  writeScript (dir </> "scancel") ["printf '%s\\n' \"$@\" > \"$(dirname \"$0\")/cancelled\""]
  path <- getEnv "PATH"
  withPath (dir <> ":" <> path) go

-- | The jobs that the stand-in @scancel@ was last given, if it was run.
cancelledIn :: FilePath -> IO (Maybe [String])
cancelledIn dir = do
  wasRun <- doesFileExist (dir </> "cancelled")
  if wasRun then Just . lines <$> readFile' (dir </> "cancelled") else pure Nothing

-- | The master's options, if its command line with the given arguments parses.
parseMaster :: [String] -> Maybe (Log.Level, BudgetLimit)
parseMaster options =
  case execParserPure defaultPrefs (info (hyperionOpts (pure ())) mempty) ("master" : options) of
    Success (HyperionMaster logThreshold limit ()) -> Just (logThreshold, limit)
    _                                              -> Nothing

-- | A job of 4 CPUs for 2 hours: 8 core-hours at its time limit.
eightCoreHours :: JobSize
eightCoreHours = MkJobSize { billedCores = 4, timeLimit = 7200 }

coreHours :: Integer -> CoreSeconds
coreHours hours = MkCoreSeconds (hours * 3600)

-- | A new budget of the given number of core-hours, whose jobs' accounts
-- are read only when the test calls 'updateLedger'.
newTestBudget :: Double -> IO Budget
newTestBudget hours =
  maybe (assertFailure "not a limit") (`newBudget` unweighted) (limitInCoreHours hours)

testLimit :: Double -> BudgetLimit
testLimit hours = maybe (error "not a limit") id (limitInCoreHours hours)

-- | A ledger with one job out, of 8 core-hours at its time limit.
oneJobOut :: Ledger
oneJobOut = emptyLedger
  { unended = Map.singleton (MkJobNumber "1") MkJobSize { billedCores = 4, timeLimit = 7200 } }

-- | Partitions as @scontrol show partition --oneliner@ prints them
-- (shortened): three with billing weights, as on Expanse, and one without.
expansePartitions :: Text
expansePartitions = T.unlines
  [ "PartitionName=shared AllowGroups=ALL Default=NO TRESBillingWeights=cpu=3600,mem=1800.00G,node=0"
  , "PartitionName=preempt AllowGroups=ALL TRESBillingWeights=cpu=2880.00,mem=1440.00G,node=0"
  , "PartitionName=gpu AllowGroups=ALL TRESBillingWeights=gres/gpu=3600,cpu=360.00,mem=37.40G,node=14400"
  , "PartitionName=main AllowGroups=ALL TRES=cpu=16,mem=40000M,node=1,billing=16"
  ]

-- | Lets other threads run for a tenth of a second.
pause :: IO ()
pause = threadDelay 100000

-- | A launcher of Slurm workers for a program @prog@ with the given budget.
testLauncher :: Budget -> SbatchOptions -> IO (WorkerLauncher JobId)
testLauncher budget opts = do
  serverState <- newServerState
  testLauncherWithServer serverState budget opts

testLauncherWithServer :: ServerState -> Budget -> SbatchOptions -> IO (WorkerLauncher JobId)
testLauncherWithServer serverState budget opts = do
  tokens <- newTokenPool Nothing
  let programInfo = ProgramInfo
        { programId       = ProgramId "prog"
        , programDatabase = "/nowhere/db.sqlite"
        , programLogDir   = "/nowhere/logs"
        , programDataDir  = "/nowhere/data"
        }
  pure $ slurmWorkerLauncher Nothing Nothing "/bin/hyperion-exe"
    MkHyperionServer { state = serverState, port = 0 } tokens budget opts programInfo

-- | Launches a worker for a service @svc@ and runs the action with its job.
-- An exception of the type @e@, of the action or of the launcher, is returned.
tryLaunchWorker :: Catch.Exception e => WorkerLauncher JobId -> (JobId -> Process a) -> IO (Either e a)
tryLaunchWorker launcher go = runProcessLocal defaultHostNameStrategy $ Catch.try $
  -- A plain selector: the field's type has a forall, which a dot cannot select.
  withLaunchedWorker launcher "w.log" (exampleWorker (ServiceId "svc") "w.log").service go

-- | 'tryLaunchWorker', for an action that is to end without an exception.
launchWorker :: WorkerLauncher JobId -> (JobId -> Process a) -> IO a
launchWorker launcher go =
  either (\(e :: Catch.SomeException) -> assertFailure (show e)) pure =<< tryLaunchWorker launcher go

-- | A launcher whose worker runs in a thread, on another node of this
-- program. The thread is put in the given variable.
threadLauncher :: MVar (Async WorkerEnd) -> WorkerLauncher ()
threadLauncher worker = WorkerLauncher
  { withLaunchedWorker = \_ service go -> do
      liftIO $ putMVar worker =<< async (runProcessLocal defaultHostNameStrategy (runWorker service))
      go ()
  , logPath            = const "/nowhere/w.log"
  , connectionTimeout  = Nothing
  , onRemoteError      = \e _ -> Catch.throwM e
  , whileCancellable   = \_ _ use -> use
  , launchLogLevel     = Log.Info
  }

-- | Launches any number of workers in threads. The action that cancels the last one is
-- put in the first variable. An error counts in the second one, and the use of the
-- worker is then run again.
retryingLauncher :: IORef (IO ()) -> IORef Int -> WorkerLauncher ()
retryingLauncher cancelLast numErrors = (threadLauncher undefinedWorker)
  { withLaunchedWorker = \logFile service go -> do
      worker <- liftIO newEmptyMVar
      withLaunchedWorker (threadLauncher worker) logFile service go
  , onRemoteError      = \_ again -> liftIO (modifyIORef numErrors (+ 1)) >> again
  , whileCancellable   = \_ cancelWorker use -> liftIO (writeIORef cancelLast cancelWorker) >> use
  }
  where undefinedWorker = error "each worker has a variable of its own"

-- | Runs a master on a node of its own. Once the master has its worker,
-- it uses the worker as the first action says, and the second action is
-- run with the transport of the master's node and the worker's thread.
withMasterAndWorker :: Process () -> (Transport -> Async WorkerEnd -> IO a) -> IO a
withMasterAndWorker useWorker go =
  NT.createTransport (NT.defaultTCPAddr "127.0.0.1" "0") NT.defaultTCPParameters >>= \case
    Left e -> assertFailure ("no transport for the master: " <> show e)
    Right transport -> do
      node <- Node.newLocalNode transport Node.initRemoteTable
      workerVar <- newEmptyMVar
      acquired <- newEmptyMVar
      let master = Node.runProcess node $ withWorker (threadLauncher workerVar) $ \_ _ ->
            liftIO (putMVar acquired ()) >> useWorker
      withAsync master $ \_ -> do
        takeMVar acquired
        worker <- takeMVar workerVar
        go transport worker `finally` cancel worker

-- | Several tests wait for another thread. One that waits for ever fails
-- after this time; a test takes well under a second.
aHangFails :: Timeout
aHangFails = mkTimeout (30 * 1000 * 1000)

-- | The tests. With the arguments @claim@ and a directory, this program claims the
-- directory, says so and waits to be killed: it is the other program in the tests of
-- 'withClaimedDir'. With the arguments of a worker, it is one.
main :: IO ()
main = getArgs >>= \case
  -- As 'Hyperion.Main.hyperionMain' does, for the tests that start workers.
  args@("worker" : _) -> do
    worker <- parseWorker args
    Log.redirectToFile worker.logFile
    void $ runProcessLocalWithRT defaultHostNameStrategy
      (initWorkerRemoteTable defaultHyperionStaticConfig (Just (serviceNodeId worker.service)))
      (runWorker worker.service)
  ["claim", dir] -> withClaimedDir "the other program" (fromString dir) $ do
    putStrLn "claimed"
    hFlush stdout
    forever (threadDelay 1000000)
  ["log", file, threads, entries] -> do
    Log.redirectToFile (fromString file)
    forConcurrently_ [1 .. read threads :: Int] $ \thread ->
      forM_ [1 .. read entries :: Int] $ \entry ->
        Log.info (testMessage entry) (thread, entry)
    getProcessID >>= signalProcess sigKILL
  ["log-kinds", file] -> do
    Log.redirectToFile (fromString file)
    -- As after a redirection made by other means. No entry may wait in the buffer.
    hSetBuffering stderr (BlockBuffering Nothing)
    Log.getLogFile >>= Log.info "log file" . (== Just (fromString file))
    Log.text "two\nlines\r\n"
    Log.info "value" (Just "a\nb" :: Maybe String)
    Log.warn "careful" (1 :: Int)
    Log.debug "left out" (error "computed" :: Int)
    Log.setThreshold Log.Debug
    Log.debug "kept" (2 :: Int)
    Log.event "Ran" ["program" .= ("a\nb" :: Text), "exitCode" .= (0 :: Int)]
    Log.err (ErrorCall "broken")
    putStrLn "from stdout"
    callProcess "echo" ["from a program"]
    _ <- try @ErrorCall (Log.throwError "λ")
    getProcessID >>= signalProcess sigKILL
  -- With the stand-in sacct of 'withFakeSacct' on PATH.
  ["log-budget", file] -> do
    Log.redirectToFile (fromString file)
    budget <- newTestBudget 20
    _ :: JobNumber <- submitWithin budget eightCoreHours (pure (MkJobNumber "7"))
    _ :: UnknownJobs <- updateLedger budget
    getProcessID >>= signalProcess sigKILL
  -- 'testProgramsMain', given a directory and the rest of the command line.
  "programs" : dir : arguments -> withArgs arguments (testProgramsMain dir testPrograms)
  "duplicates" : dir : arguments ->
    withArgs arguments (testProgramsMain dir (testPrograms <> take 1 testPrograms))
  _ -> runTests

-- | What a program of 'testPrograms' is given.
newtype TestSettings = MkTestSettings { numPoints :: Int }

instance Aeson.ToJSON TestSettings where
  toJSON settings = Aeson.object [ "numPoints" .= settings.numPoints ]

-- | They leave a file @ran@ beside their data directory when they start.
testPrograms :: [ClusterProgram]
testPrograms =
  [ testProgram "test-finishes" "Ends without an error" (const (pure ()))
  , testProgram "test-fails" "Ends with an error" $ const $
      liftIO (throwIO (ErrorCall "with a password"))
  , testProgram "test-waits" "Does not end" (const (forever (liftIO (threadDelay 1000000))))
  , testProgram "test-spoils-data" "Puts a file where its data directory was" $ \dataDir ->
      liftIO $ removeDirectoryRecursive dataDir >> writeFile dataDir ""
  ]
  where
    testProgram name description go = clusterProgram name description (MkTestSettings 3) $
      \settings -> do
        programInfo <- asks toProgramInfo
        -- Beside the database, as a test makes it impossible to write into the data directory.
        liftIO $ writeFile (toString programInfo.programDatabase <> "-ran")
          (show settings.numPoints)
        go (toString programInfo.programDataDir)

-- | The main function of an executable with these programs, which keeps everything in the
-- given directory. It uses an external program @tool@ there.
testProgramsMain :: FilePath -> [ClusterProgram] -> IO ()
testProgramsMain dir = clusterProgramsMain
  (defaultHyperionConfig (fromString dir)) { hyperionCommand = Just "/bin/true" }
  defaultHyperionStaticConfig
  MkInstallation
    { code = recordedCode
        "{\"site\":\"test-site\",\"repositories\":{\"here\":{\"commit\":\"abc\",\
        \\"changes\":\"+new\",\"changedWithoutContents\":[]}},\"dependencies\":{}}"
    , externalPrograms = Map.singleton "tool" MkProgram
        { executable = fromString (dir </> "tool")
        , environmentVariables = Map.singleton "SECRET" "swordfish"
        }
    }

-- | What 'testProgramsMain' did with the given arguments.
data ProgramsRun = MkProgramsRun
  { exitCode :: ExitCode
  , output   :: String -- ^ Also what it wrote to its standard error
  , files    :: [FilePath] -- ^ In its directory, those in directories included
  , records  :: [Aeson.Object]
  }

-- | Runs this program as the given one of its modes, @programs@ or @duplicates@, in the
-- given directory with a @tool@ in it.
runPrograms :: String -> FilePath -> [String] -> IO ProgramsRun
runPrograms mode dir arguments = do
  self <- getExecutablePath
  (exitCode, out, err) <- readProcessWithExitCode self (mode : dir : arguments) ""
  getProgramsRun dir exitCode (out <> err)

getProgramsRun :: FilePath -> ExitCode -> String -> IO ProgramsRun
getProgramsRun dir exitCode output = do
  files <- lines <$> readProcess "find" [dir, "-type", "f", "-not", "-name", "tool"] ""
  records <- mapM (Aeson.throwDecodeStrict <=< ByteString.readFile)
    (filter ("/run-record.json" `isSuffixOf`) files)
  pure MkProgramsRun
    { exitCode = exitCode, output = output, files = files, records = records }

withTool :: (FilePath -> IO a) -> IO a
withTool go = withTestDir $ \dir -> writeScript (dir </> "tool") [] >> go dir

-- | Waits until the condition holds, which is looked at a hundred times a second.
waitUntil :: IO Bool -> IO ()
waitUntil condition = do
  holds <- condition
  unless holds $ threadDelay 10000 >> waitUntil condition

theRecord :: ProgramsRun -> IO Aeson.Object
theRecord run = case run.records of
  [record] -> pure record
  records  -> assertFailure (show (length records) <> " records")

-- | The run ended with an error before it made anything.
assertRefused :: ProgramsRun -> IO ()
assertRefused run = do
  run.exitCode @?= ExitFailure 1
  run.files @?= []

-- | A short message, or for every other entry one that is longer than the
-- buffer of a 'System.IO.Handle'.
testMessage :: Int -> Text
testMessage entry
  | even entry = "short"
  | otherwise  = T.replicate 1000 "0123456789"

-- | The lines of the log of this program, run with the given arguments. It is
-- killed when it has made its last entry. The file has a line before it starts, which
-- has to stay, and is left out here.
logOfKilled :: String -> [String] -> IO [Text]
logOfKilled mode arguments = withTestDir $ \dir -> do
  self <- getExecutablePath
  let file = dir </> "logs" </> "the.log"
  createDirectory (dir </> "logs")
  writeFile file "earlier\n"
  process <- spawnProcess self (mode : file : arguments)
  end <- waitForProcess process
  end @?= ExitFailure (-9)
  found <- T.lines . T.decodeUtf8 <$> ByteString.readFile file
  take 1 found @?= ["earlier"]
  pure (drop 1 found)

-- | The rest of a log entry after its time, if it begins with one.
afterTime :: Text -> Maybe Text
afterTime line = case T.breakOn " " line of
  (time, rest)
    | T.length time == T.length "2026-12-22T22:32:34.123-08:00"
    , Just _ <- parseTimeM @Maybe @ZonedTime False defaultTimeLocale "%Y-%m-%dT%H:%M:%S%Q%Ez" (T.unpack time)
    -> T.stripPrefix " " rest
  _ -> Nothing

-- Sequential: several tests change PATH, which all tests share.
runTests :: IO ()
runTests = defaultMain $ localOption aHangFails $ dependentTestGroup "hyperion" AllFinish
  [ testGroup "hyperionWorkerCommand parses back into the same worker"
    [ testCase "log file in a job's log directory" $ do
        let worker = exampleWorker (ServiceId "gd")
              "/expanse/lustre/scratch/dsd/temp_project/logs/2026-10/GjiQl/0/exp-8-21.53.log"
        parsed <- parseWorker (map toString (testWorkerCommand worker).arguments)
        parsed @?= worker
    , testCase "--debug-log sets the master's threshold, which is INFO without it" $
        map (fmap fst . parseMaster) [[], ["--debug-log"]] @?= [Just Log.Info, Just Log.Debug]
    , testCase "with entries for looking for a fault in its log" $ do
        let worker = (exampleWorker (ServiceId "gd") "w.log") { logThreshold = Log.Debug }
        parsed <- parseWorker (map toString (testWorkerCommand worker).arguments)
        parsed @?= worker
    , testCase "through sh, log file path with spaces" $
        withTestDir $ \dir -> do
          printArgs <- writePrintArgs dir
          let worker = exampleWorker (ServiceId "AAAAAAAAAAJlbQ") "/tmp/a log dir/worker 1.log"
          parsed <- parseWorker =<< argsAfterShell printArgs (testWorkerCommand worker).arguments
          parsed @?= worker
    ]
  , testCase "shellEsc keeps the command and every argument as is" $
      withTestDir $ \dir -> do
        printArgs <- writePrintArgs dir
        printed <- argsAfterShell printArgs trickyArgs
        printed @?= map toString trickyArgs
  , dependentTestGroup "sbatchCommand" AllFinish
    [ testCase "passes options, preamble and arguments as they are" $
        withTestDir $ \dir -> withFakeSbatch dir $ do
          printArgs <- writePrintArgs dir
          let jobDir = dir </> "job dir"
              opts = defaultSbatchOptions
                { jobName        = Just "it's a job"
                , chdir          = Just (fromString jobDir)
                , exclude        = Just "exp-10-34"
                , scriptPreamble = Just "echo pre; echo amble"
                }
          jobId <- sbatchCommand opts (fromString printArgs) trickyArgs
          jobId @?= MkJobNumber "42"
          sbatchArgs <- lines <$> readFile' (dir </> "args")
          sbatchArgs @?=
            [ "--job-name", "it's a job", "-D", jobDir, "--nodes", "1"
            , "--ntasks-per-node", "1", "--time", "24:00:00", "--exclude", "exp-10-34"
            , "--no-requeue" ]
          printed <- readProcess "sh" [dir </> "script"] ""
          lines printed @?= ["pre", "amble"] ++ map toString trickyArgs
    , testCase "does not pass on the variables of the job that the caller runs in" $
        withTestDir $ \dir -> withFakeSbatch dir $ do
          _ <- sbatchCommand defaultSbatchOptions "true" []
            `withVariable` ("SLURM_CPU_BIND", "quiet,mask_cpu:0x1")
            `withVariable` ("SLURM_CONF", "/etc/slurm/slurm.conf")
            `withVariable` ("HYPERION_TEST_INHERITED", "inherited")
          environment <- readFile' (dir </> "environment")
          environment @?= "HYPERION_TEST_INHERITED=inherited\nSLURM_CONF=/etc/slurm/slurm.conf\n"
    , testCase "the command line gives the nodes to exclude, and the size that the budget counts" $
        case execParserPure defaultPrefs (info sbatchOptionsParser mempty)
               ["--exclude", "exp-10-34", "--nodes", "2", "--ntasks-per-node", "3", "--time", "00:01:30"] of
          Success opts -> (opts.exclude, jobSize opts)
            @?= (Just "exp-10-34", MkJobSize { billedCores = 6, timeLimit = 90 })
          _ -> assertFailure "the options did not parse"
    , testCase "reports an sbatch that cannot be started as SbatchError" $
        withTestDir $ \dir -> withPath dir $ do
          outcome <- try @SbatchError (sbatchCommand defaultSbatchOptions "true" [])
          case outcome of
            Left (SbatchError (Left _) _) -> pure ()
            _ -> assertFailure ("expected an SbatchError with a Left result, got " <> show outcome)
    ]
  , testGroup "KeyValMap: the newest entry of a key is the one read"
    [ testCase "lookup, two writes in the same second" $ do
        -- The table's times have a resolution of one second, so both rows have the same time.
        found <- withTestDatabase $ do
          DB.insert testMap "k" "first"
          DB.insert testMap "k" "second"
          DB.lookup testMap "k"
        found @?= Just "second"
    , testCase "lookupAll, two writes in the same second" $ do
        found <- withTestDatabase $ do
          DB.insert testMap "a" "first"
          DB.insert testMap "b" "only"
          DB.insert testMap "a" "second"
          DB.lookupAll testMap
        found @?= [("b", "only"), ("a", "second")]
    , testCase "the entry written last is read, also if its time is earlier" $ do
        (one, every) <- withTestDatabase $ do
          insertAt "2026-01-02 00:00:00" "k" "first"
          insertAt "2026-01-01 00:00:00" "k" "second"
          (,) <$> DB.lookup testMap "k" <*> DB.lookupAll testMap
        one @?= Just "second"
        every @?= [("k", "second")]
    ]
  , testGroup "a computation in steps"
    [ testCase "goes on from the last state that was saved" $ do
        ran <- newIORef []
        (stopped, result) <- withTestDatabase $ do
          stopped <- Catch.try $ countPersistent (countTo 5 ran (Just 3))
          result <- countPersistent (countTo 5 ran Nothing)
          pure (stopped, result)
        stopped @?= Left (ErrorCall "stopped")
        result @?= "at 5"
        states <- readIORef ran
        -- The step from 3 was stopped, so it is the one that runs again.
        reverse states @?= [0, 1, 2, 3, 3, 4]
    , testCase "that is done computes nothing more, and goes on if it is to go further" $ do
        ran <- newIORef []
        results <- withTestDatabase $
          mapM (\end -> countPersistent (countTo end ran Nothing)) [2, 2, 3]
        results @?= ["at 2", "at 2", "at 3"]
        states <- readIORef ran
        reverse states @?= [0, 1, 2]
    , testCase "ends with an error if a step changes nothing" $ do
        result <- try $ runSteps (const (pure ())) (MkStep (Continue . pure)) (0 :: Int)
        result @?= (Left MkStateUnchanged :: Either StateUnchanged ())
    ]
  , testGroup "a claimed directory"
    [ testCase "cannot be claimed twice in one program, and can be when the claim ends" $
        withTestDir $ \dir -> do
          let claim = withClaimedDir "we" (fromString dir)
          claim (try (claim (pure ()))) >>=
            (@?= Left (MkWorkDirInUse (fromString dir) "we (this program)"))
          claim (pure ())
    , testCase "can be claimed after an action that throws an error" $
        withTestDir $ \dir -> do
          let claim = withClaimedDir "we" (fromString dir)
          stopped <- try (claim (throwIO (ErrorCall "stopped")))
          stopped @?= (Left (ErrorCall "stopped") :: Either ErrorCall ())
          claim (pure ())
    , testCase "cannot be claimed by another program, and can be once that is killed" $
        withTestDir $ \dir -> do
          self <- getExecutablePath
          let claim = withClaimedDir "we" (fromString dir) (pure ())
          let claiming = (proc self ["claim", dir]) { std_out = CreatePipe }
          withCreateProcess claiming $ \_ out _ other -> do
            line <- maybe (assertFailure "no output") hGetLine out
            line @?= "claimed"
            result <- try claim
            result @?= Left (MkWorkDirInUse (fromString dir) "the other program")
            Just pid <- getPid other
            signalProcess sigKILL pid
            _ <- waitForProcess other
            claim
    , testCase "is the same for the same object, and is made again if it was deleted" $
        withTestDir $ \dir -> withTestDatabase $ do
          dbConfig <- ask
          let env = MkWorkDirEnv dbConfig ProgramInfo
                { programId       = ProgramId "test"
                , programDatabase = fromString (dir </> "unused.sqlite")
                , programLogDir   = fromString (dir </> "logs")
                , programDataDir  = fromString (dir </> "data")
                }
              getWorkDir object = flip runReaderT env $
                withWorkDir (object :: String) $ \workDir -> do
                  exists <- liftIO $ doesDirectoryExist (toString workDir.path)
                  pure (workDir, exists)
          liftIO $ do
            first <- getWorkDir "a"
            other <- getWorkDir "b"
            removeDirectoryRecursive (dir </> "data")
            again <- getWorkDir "a"
            again @?= first
            snd again @?= True
            assertBool "two objects have one directory" (fst first /= fst other)
    , testCase "is not kept by a program that was started meanwhile" $
        withTestDir $ \dir -> do
          self <- getExecutablePath
          let claim = withClaimedDir "we" (fromString dir)
          sleeper <- claim (spawnProcess "sleep" ["60"])
          -- Another program, since this one would not notice.
          flip finally (terminateProcess sleeper >> waitForProcess sleeper) $
            withCreateProcess (proc self ["claim", dir]) { std_out = CreatePipe } $ \_ out _ _ -> do
              line <- maybe (assertFailure "no output") hGetLine out
              line @?= "claimed"
    , testCase "can be claimed again at once while another thread starts programs" $
        withTestDir $ \dir -> do
          let claim = withClaimedDir "we" (fromString dir) (pure ())
          -- 'claim' throws an error if it is refused.
          withAsync (forever (readProcess "true" [] "")) $ \_ ->
            replicateM_ 1000 claim
    ]
  , testGroup "the log of a program that is killed"
    [ testCase "has every entry of every thread, each on a line of its own" $ do
        let threads = 8
            entries = 200
        found <- logOfKilled "log" [show threads, show entries]
        let expected = Set.fromList
              [ Just ("INFO " <> testMessage entry <> ": " <> T.pack (show (thread, entry)))
              | thread <- [1 .. threads], entry <- [1 .. entries] ]
            got = Set.fromList (map afterTime found)
        -- Counts, since the entries themselves are megabytes.
        (Set.size (expected Set.\\ got), Set.size (got Set.\\ expected)) @?= (0, 0)
        length found @?= threads * entries
    , testCase "gives the time, the level and the message on one line, from the threshold up" $ do
        found <- logOfKilled "log-kinds" []
        map (\line -> fromMaybe line (afterTime line)) found @?=
          [ "INFO log file: True"
          , "INFO two\\nlines\\r"
          , "INFO value: Just \"a\\nb\""
          , "WARN careful: 1"
          , "DEBUG kept: 2"
          , "INFO Ran {\"program\":\"a\\nb\",\"exitCode\":0}"
          , "ERROR broken"
          , "from stdout"
          , "from a program"
          , "ERROR λ"
          ]
    ]
  , testGroup "the database"
    [ testCase "is written to once another connection has given up its lock" $ do
        -- Without the wait for the lock, the insert fails and is tried again
        -- after 10 seconds or more.
        found <- withTestDatabaseFile $ \file -> do
          config <- ask
          liftIO $ Sql.withConnection file $ \other -> do
            Sql.execute_ other "begin immediate"
            withAsync (runReaderT (DB.insert testMap "k" "written") config) $ \insertion -> do
              threadDelay 500000
              whileLocked <- poll insertion
              Sql.execute_ other "commit"
              inTime <- Timeout.timeout 5000000 (wait insertion)
              pure (isNothing whileLocked, inTime)
        found @?= (True, Just ())
    , testCase "finds a key by the index, also if it was made without one" $ do
        plan <- withTestDatabase $ do
          DB.withConnection $ \conn -> Sql.execute_ conn "drop index hyperion_key_val_by_key"
          DB.setupKeyValTable
          DB.withConnection $ \conn -> Sql.query_ conn
            "explain query plan select val from hyperion_key_val \
            \where kv_map = 'm' and key = 'k' order by rowid desc limit 1"
        let details = [detail | (_, _, _, detail) <- plan :: [(Int, Int, Int, String)]]
        assertBool (show details) $
          any ("USING INDEX hyperion_key_val_by_key (kv_map=? AND key=?)" `isInfixOf`) details
    ]
  , dependentTestGroup "scancel" AllFinish
    [ testCase "is given the job" $
        withTestDir $ \dir -> do
          writeScript (dir </> "scancel") ["printf '%s\\n' \"$@\" > \"$(dirname \"$0\")/args\""]
          path <- getEnv "PATH"
          withPath (dir <> ":" <> path) $ scancel (MkJobNumber "41")
          cancelled <- lines <$> readFile' (dir </> "args")
          cancelled @?= ["41"]
    , testCase "reports a failure as ScancelError" $
        withTestDir $ \dir -> do
          writeScript (dir </> "scancel") ["exit 1"]
          path <- getEnv "PATH"
          outcome <- try (withPath (dir <> ":" <> path) (scancel (MkJobNumber "41")))
          case outcome of
            Left (MkScancelError (MkJobNumber "41") (ExitedWith { exitCode = 1 })) -> pure ()
            _ -> assertFailure ("expected a ScancelError, got " <> show outcome)
    ]
  , testGroup "a Slurm command"
    [ testCase "that does not end is stopped, and reported" $
        withTestDir $ \dir -> do
          writeScript (dir </> "hangs") ["exec sleep 20"]
          outcome <- runSlurmCommandWithin 1 (dir </> "hangs") []
          outcome @?= Left (NoAnswerWithin 1)
    , testCase "that cannot be started is reported" $ do
        outcome <- runSlurmCommandWithin 1 "/nowhere/sacct" []
        case outcome of
          Left (NotRun _) -> pure ()
          _               -> assertFailure ("expected NotRun, got " <> show outcome)
    ]
  , testGroup "the period of a Slurm job"
    [ testCase "is the start and the end that Slurm gives" $
        jobPeriodFrom (Just "1797850261") (Just "1797850321")
          @?= Just (MkJobPeriod (posixSecondsToUTCTime 1797850261) (posixSecondsToUTCTime 1797850321))
    , testCase "is absent outside a Slurm job" $
        jobPeriodFrom Nothing Nothing @?= Nothing
    , testCase "is absent when a time cannot be read" $
        jobPeriodFrom (Just "1797850261") (Just "soon") @?= Nothing
    ]
  , testGroup "sacct's accounts of jobs"
    [ testCase "a completed job is billed by what was allocated to it" $
        parseJobAccounts "30632|COMPLETED|114|main|billing=1,cpu=1,mem=2500M,node=1|billing=2,cpu=2,mem=5000M,node=1\n"
          @?= Right (Map.singleton (MkJobNumber "30632")
                MkJobAccount { state = Ended "COMPLETED", elapsed = 114, billing = 2, partition = "main" })
    , testCase "a job cancelled before it started, with who cancelled it" $
        parseJobAccounts "30636|CANCELLED by 1005|0|main|billing=1,cpu=1,mem=2500M,node=1|\n"
          @?= Right (Map.singleton (MkJobNumber "30636")
                MkJobAccount { state = Ended "CANCELLED", elapsed = 0, billing = 1, partition = "main" })
    , testCase "a pending and a running job have not ended" $
        parseJobAccounts
          "7|PENDING|0|main|billing=4,cpu=4,node=1|\n8|RUNNING|5|main|billing=4,cpu=4,node=1|billing=8,cpu=8,node=1\n"
          @?= Right (Map.fromList
                [ (MkJobNumber "7", MkJobAccount { state = NotEnded, elapsed = 0, billing = 4, partition = "main" })
                , (MkJobNumber "8", MkJobAccount { state = NotEnded, elapsed = 5, billing = 8, partition = "main" })
                ])
    , testCase "no lines, for jobs the accounting does not know" $
        parseJobAccounts "" @?= Right Map.empty
    , testCase "each of Slurm's states either has ended or has not" $
        [ fmap (fmap (.state) . Map.elems)
            (parseJobAccounts ("7|" <> word <> "|5|main|billing=4|billing=4"))
        | word <- statesNotEnded ++ statesEnded
        ] @?= map (const (Right [NotEnded])) statesNotEnded ++ map (Right . pure . Ended) statesEnded
    , testCase "an unknown state is an error, not an ended job, and the error says which" $
        case parseJobAccounts "8|RUNNING|5|main|billing=4|billing=4\n7|SPECIAL_EXIT|5|main|billing=4|billing=4\n" of
          Left (SacctUnreadable "7|SPECIAL_EXIT|5|main|billing=4|billing=4" why)
            | "unknown job state SPECIAL_EXIT" `isInfixOf` why -> pure ()
          other -> assertFailure ("expected the line and its state, got " <> show other)
    , testCase "a job without a billing figure is an error, not a free job" $
        case parseJobAccounts "7|COMPLETED|5|main|cpu=4|cpu=4\n" of
          Left (SacctUnreadable _ why) | "no billing figure" `isInfixOf` why -> pure ()
          other -> assertFailure ("expected a line without a billing figure, got " <> show other)
    , testCase "what a partition bills for a CPU is read from its weights, and is 1 without them" $
        case parseBillingPerCpu expansePartitions of
          Right weights -> map (billingPerCpuIn weights) ["shared", "preempt", "gpu", "main", "other"]
            @?= [3600, 2880, 360, 1, 1]
          Left e -> assertFailure (show e)
    , testCase "a job that waits for any of several partitions gets the smallest of their weights" $
        fmap (`billingPerCpuIn` "shared,preempt") (parseBillingPerCpu expansePartitions) @?= Right 2880
    , testCase "a partition that bills nothing for a CPU counts by Slurm's figure as it is" $
        fmap (`billingPerCpuIn` "gpu") (parseBillingPerCpu "PartitionName=gpu TRESBillingWeights=gres/gpu=3600,cpu=0\n")
          @?= Right 1
    , testCase "a weight of a CPU that is not a number is an error, not a weight of 1" $
        case parseBillingPerCpu "PartitionName=shared TRESBillingWeights=cpu=many,mem=1G\n" of
          Left (ScontrolUnreadable _ why) | "not a number" `isInfixOf` why -> pure ()
          other -> assertFailure ("expected an unreadable weight, got " <> show other)
    ]
  , dependentTestGroup "the budget for Slurm jobs" AllFinish
    [ testCase "--core-hours is a finite number, not negative, and 0 if it is left out" $
        map (fmap (limitAmount . snd) . parseMaster)
          [ [], ["--core-hours", "100"], ["--core-hours", "0.5"], ["--core-hours=0"], ["--core-hours=-5"]
          , ["--core-hours", "NaN"], ["--core-hours", "Infinity"], ["--core-hours", "1e999"]
          , ["--core-hours", "0.0002"] ]
          @?= [ Just 0, Just (coreHours 100), Just 1800, Just 0, Nothing, Nothing, Nothing, Nothing
              , Just 0 ]
    , testCase "a job that fits is admitted" $
        admission (testLimit 20) oneJobOut (coreHours 12) @?= Admit
    , testCase "a job that does not fit waits while a job is out" $
        admission (testLimit 20) oneJobOut (coreHours 13) @?= Wait
    , testCase "a job that does not fit waits while a job is being submitted" $
        admission (testLimit 20) emptyLedger { submitting = coreHours 8 } (coreHours 13) @?= Wait
    , testCase "a job that does not fit is refused when no job is out" $
        admission (testLimit 20) emptyLedger { used = coreHours 8 } (coreHours 13) @?= Refuse
    , testCase "a job counts at its time limit, then as Slurm bills it, then at what it used" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          budget <- newTestBudget 20
          job <- submitWithin budget eightCoreHours (pure (MkJobNumber "7"))
          submitted <- readLedger budget
          (committed submitted, submitted.used) @?= (coreHours 8, 0)
          -- Slurm gave the job 8 CPUs for the 4 it asked for.
          sacctSays dir ["7|RUNNING|60|main|billing=4,cpu=4,node=1|billing=8,cpu=8,node=1"]
          unknownWhileRunning <- updateLedger budget
          running <- readLedger budget
          (committed running, running.used) @?= (coreHours 16, 0)
          -- Half an hour on 8 CPUs.
          sacctSays dir ["7|COMPLETED|1800|main|billing=4,cpu=4,node=1|billing=8,cpu=8,node=1"]
          unknownWhenEnded <- updateLedger budget
          ended <- readLedger budget
          ended @?= emptyLedger { used = coreHours 4 }
          job @?= MkJobNumber "7"
          [unknownWhileRunning, unknownWhenEnded] @?= replicate 2 (MkUnknownJobs Set.empty)
    , testCase "the log says how a job ended, what it used and what the budget is" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          sacctSays dir ["7|TIMEOUT|1800|main|billing=4,cpu=4,node=1|billing=8,cpu=8,node=1"]
          found <- logOfKilled "log-budget" []
          map afterTime found @?=
            [ Just "INFO Job ended {\"job\":\"7\",\"state\":\"TIMEOUT\",\"coreHoursUsed\":4.0}"
            , Just "INFO Budget {\"coreHoursUsed\":4.0,\"coreHoursBudget\":20.0}"
            ]
    , testCase "a job is counted in units of what its partition bills for a CPU" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          weights <- either (assertFailure . show) pure (parseBillingPerCpu expansePartitions)
          budget <- newBudget (testLimit 20) weights
          _ :: JobNumber <- submitWithin budget eightCoreHours (pure (MkJobNumber "7"))
          -- 4 CPUs with the memory of 6: billed like 6 CPUs.
          sacctSays dir ["7|RUNNING|60|shared|billing=21600,cpu=4,mem=12G,node=1|billing=21600,cpu=4,mem=12G,node=1"]
          _ :: UnknownJobs <- updateLedger budget
          running <- readLedger budget
          (committed running, running.used) @?= (coreHours 12, 0)
          -- Twenty minutes of it.
          sacctSays dir ["7|COMPLETED|1200|shared|billing=21600,cpu=4,mem=12G,node=1|billing=21600,cpu=4,mem=12G,node=1"]
          _ :: UnknownJobs <- updateLedger budget
          ended <- readLedger budget
          ended @?= emptyLedger { used = coreHours 2 }
    , testCase "a budget is not started when the partitions' weights cannot be read" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          scontrolSays dir ["PartitionName=shared TRESBillingWeights=cpu=many"]
          outcome <- try $
            withBudgetEvery 0.05 (testLimit 10) (\_ -> assertFailure "it was started")
          case outcome :: Either ScontrolError () of
            Left (ScontrolUnreadable _ _) -> pure ()
            _ -> assertFailure ("expected unreadable weights, got " <> show outcome)
    , testCase "a job that ends before it is first asked about is billed by what was allocated to it" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          budget <- newTestBudget 20
          _ :: JobNumber <- submitWithin budget eightCoreHours (pure (MkJobNumber "7"))
          -- Half an hour on the 8 CPUs that Slurm gave it for the 4 it asked for.
          sacctSays dir ["7|COMPLETED|1800|main|billing=4,cpu=4,node=1|billing=8,cpu=8,node=1"]
          _ :: UnknownJobs <- updateLedger budget
          ledger <- readLedger budget
          ledger @?= emptyLedger { used = coreHours 4 }
    , testCase "an accounting that fails, whatever it prints, changes no count" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          budget <- newTestBudget 20
          _ :: JobNumber <- submitWithin budget eightCoreHours (pure (MkJobNumber "7"))
          before <- readLedger budget
          sacctSays dir ["7|COMPLETED|1800|main|billing=4,cpu=4,node=1|billing=4,cpu=4,node=1"]
          sacctExits dir 1
          outcome <- try (updateLedger budget)
          after <- readLedger budget
          case outcome of
            Left (SacctFailed (ExitedWith { exitCode = 1 })) -> after @?= before
            _ -> assertFailure ("expected a failed sacct, got " <> show outcome)
    , testCase "a budget of 0 refuses every job, and needs no accounting" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          sacctExits dir 1
          outcome <- withBudgetEvery 0.05 (testLimit 0) $ \budget ->
            try (submitWithin budget eightCoreHours (assertFailure "the job was submitted"))
          case outcome of
            Left (MkBudgetExhausted
              { limitInCoreHours = 0, usedInCoreHours = 0
              , jobCostInCoreHours = 8 }) ->
              pure ()
            _ -> assertFailure ("expected BudgetExhausted, got " <> show outcome)
    , testCase "a budget is not started on an accounting that cannot be asked" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          sacctExits dir 1
          outcome <- try $
            withBudgetEvery 0.05 (testLimit 10) (\_ -> assertFailure "it was started")
          case outcome :: Either SacctError () of
            Left (SacctFailed (ExitedWith { exitCode = 1 })) -> pure ()
            _ -> assertFailure ("expected a failed sacct, got " <> show outcome)
    , testCase "the accounting is asked again and again, also after it has failed" $
        withTestDir $ \dir -> withFakeSacct dir $
          withBudgetEvery 0.05 (testLimit 10) $ \budget -> do
            _ :: JobNumber <- submitWithin budget eightCoreHours (pure (MkJobNumber "7"))
            secondSubmitted <- newIORef False
            let submitSecond = writeIORef secondSubmitted True >> pure (MkJobNumber "8")
            withAsync (submitWithin budget eightCoreHours submitSecond) $ \second -> do
              -- The first job has ended after half an hour, and the
              -- accounting fails for several rounds.
              sacctSays dir ["7|COMPLETED|1800|main|billing=4,cpu=4,node=1|billing=4,cpu=4,node=1"]
              sacctExits dir 1
              pause >> pause >> pause
              submittedWhileItFails <- readIORef secondSubmitted
              sacctExits dir 0
              job <- wait second
              (submittedWhileItFails, job) @?= (False, MkJobNumber "8")
    , testCase "a job cancelled before it started costs nothing" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          budget <- newTestBudget 20
          _ :: JobNumber <- submitWithin budget eightCoreHours (pure (MkJobNumber "7"))
          sacctSays dir ["7|CANCELLED by 1005|0|main|billing=4,cpu=4,node=1|"]
          _ :: UnknownJobs <- updateLedger budget
          ledger <- readLedger budget
          ledger @?= emptyLedger
    , testCase "the jobs out are asked about in one call, and one that is unknown stays at its time limit" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          budget <- newTestBudget 20
          _ :: JobNumber <- submitWithin budget eightCoreHours (pure (MkJobNumber "7"))
          _ :: JobNumber <- submitWithin budget eightCoreHours (pure (MkJobNumber "8"))
          sacctSays dir ["8|COMPLETED|900|main|billing=4,cpu=4,node=1|billing=4,cpu=4,node=1"]
          unknown <- updateLedger budget
          unknown @?= MkUnknownJobs (Set.singleton (MkJobNumber "7"))
          ledger <- readLedger budget
          (committed ledger, ledger.used) @?= (coreHours 9, coreHours 1)
          calls <- lines <$> readFile' (dir </> "sacct-calls")
          calls @?=
            ["--allocations --noheader --parsable2 --format JobIDRaw,State,ElapsedRaw,Partition,ReqTRES,AllocTRES --jobs 7,8"]
    , testCase "with no job out, the accounting is not asked" $
        withTestDir $ \dir -> withPath dir $ do
          budget <- newTestBudget 20
          unknown <- updateLedger budget
          unknown @?= MkUnknownJobs Set.empty
    , testCase "a job that does not fit is refused, and not submitted, when no job is out" $ do
        budget <- newTestBudget 6
        outcome <- try (submitWithin budget eightCoreHours (assertFailure "the job was submitted"))
        case outcome of
          Left (MkBudgetExhausted
            { limitInCoreHours = 6, usedInCoreHours = 0
            , jobCostInCoreHours = 8 }) ->
            pure ()
          _ -> assertFailure ("expected BudgetExhausted, got " <> show outcome)
    , testCase "a job that does not fit waits for a job that is out, and is submitted when there is room" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          budget <- newTestBudget 10
          _ :: JobNumber <- submitWithin budget eightCoreHours (pure (MkJobNumber "7"))
          secondSubmitted <- newIORef False
          let submitSecond = writeIORef secondSubmitted True >> pure (MkJobNumber "8")
          withAsync (submitWithin budget eightCoreHours submitSecond) $ \second -> do
            pause
            submittedWhileFirstOut <- readIORef secondSubmitted
            -- The first job ends after half an hour: 2 core-hours.
            sacctSays dir ["7|COMPLETED|1800|main|billing=4,cpu=4,node=1|billing=4,cpu=4,node=1"]
            _ :: UnknownJobs <- updateLedger budget
            job <- wait second
            (submittedWhileFirstOut, job) @?= (False, MkJobNumber "8")
          ledger <- readLedger budget
          (committed ledger, ledger.used, Map.keys ledger.unended)
            @?= (coreHours 10, coreHours 2, [MkJobNumber "8"])
    , testCase "a job that waited is refused if the jobs that were out leave no room" $
        withTestDir $ \dir -> withFakeSacct dir $ do
          budget <- newTestBudget 10
          _ :: JobNumber <- submitWithin budget eightCoreHours (pure (MkJobNumber "7"))
          withAsync (try (submitWithin budget eightCoreHours (assertFailure "the job was submitted"))) $ \second -> do
            pause
            -- The first job ran to its time limit.
            sacctSays dir ["7|TIMEOUT|7200|main|billing=4,cpu=4,node=1|billing=4,cpu=4,node=1"]
            _ :: UnknownJobs <- updateLedger budget
            outcome <- wait second
            case outcome of
              Left (MkBudgetExhausted
                { limitInCoreHours = 10, usedInCoreHours = 8
                , jobCostInCoreHours = 8 }) ->
                pure ()
              _ -> assertFailure ("expected BudgetExhausted, got " <> show outcome)
    , testCase "a submission that fails gives its room back" $ do
        budget <- newTestBudget 20
        outcome <- try (submitWithin budget eightCoreHours (throwIO (ErrorCall "sbatch failed")))
        ledger <- readLedger budget
        (outcome, ledger) @?= (Left (ErrorCall "sbatch failed"), emptyLedger)
    ]
  , dependentTestGroup "the launcher of Slurm workers" AllFinish
    [ testCase "names the job, counts it, and leaves it alone when its worker was used without error" $
        withTestDir $ \dir -> withFakeSbatch dir $ withFakeScancel dir $ do
          budget <- newTestBudget 100
          launcher <- testLauncher budget defaultSbatchOptions { jobName = Just "group:run" }
          job <- launchWorker launcher pure
          sbatchArgs <- lines <$> readFile' (dir </> "args")
          cancelled <- cancelledIn dir
          ledger <- readLedger budget
          (job, take 2 sbatchArgs, cancelled)
            @?= (JobId (MkJobNumber "42"), ["--job-name", "group:run-prog-svc"], Nothing)
          -- The default options: 1 CPU for 24 hours.
          ledger @?= emptyLedger
            { unended = Map.singleton (MkJobNumber "42")
                MkJobSize { billedCores = 1, timeLimit = 86400 } }
    , testCase "without a name in the options, names the job by the program and the service" $
        withTestDir $ \dir -> withFakeSbatch dir $ do
          budget <- newTestBudget 100
          launcher <- testLauncher budget defaultSbatchOptions
          launchWorker launcher (\_ -> pure ())
          sbatchArgs <- lines <$> readFile' (dir </> "args")
          take 2 sbatchArgs @?= ["--job-name", "prog-svc"]
    , testCase "cancels the job when the use of its worker ends in an error" $
        withTestDir $ \dir -> withFakeSbatch dir $ withFakeScancel dir $ do
          budget <- newTestBudget 100
          launcher <- testLauncher budget defaultSbatchOptions
          outcome <- tryLaunchWorker launcher $ \_ ->
            liftIO (throwIO (ErrorCall "the computation failed"))
          cancelled <- cancelledIn dir
          (outcome :: Either ErrorCall ()) @?= Left (ErrorCall "the computation failed")
          cancelled @?= Just ["42"]
    , testCase "reports the error of the worker's use, also if the job cannot be cancelled" $
        withTestDir $ \dir -> withFakeSbatch dir $ do
          writeScript (dir </> "scancel") ["exit 1"]
          budget <- newTestBudget 100
          launcher <- testLauncher budget defaultSbatchOptions
          outcome <- tryLaunchWorker launcher $ \_ ->
            liftIO (throwIO (ErrorCall "the computation failed"))
          (outcome :: Either ErrorCall ()) @?= Left (ErrorCall "the computation failed")
    , testCase "submits no job that does not fit in the budget" $
        withTestDir $ \dir -> withFakeSbatch dir $ do
          budget <- newTestBudget 12
          launcher <- testLauncher budget defaultSbatchOptions
          outcome <- tryLaunchWorker launcher (\_ -> pure ())
          wasSubmitted <- doesFileExist (dir </> "args")
          case outcome of
            Left (MkBudgetExhausted
              { limitInCoreHours = 12
              , jobCostInCoreHours = 24 }) -> wasSubmitted @?= False
            _ -> assertFailure ("expected BudgetExhausted, got " <> show outcome)
    ]
  , dependentTestGroup "a worker" AllFinish
    [ testCase "ends when its master has no more use for it" $
        withMasterAndWorker (pure ()) $ \_ worker -> do
          end <- wait worker
          end @?= ToldToShutDown
    , testCase "stays while its master lives" $
        withMasterAndWorker (liftIO (forever pause)) $ \_ worker -> do
          pause >> pause >> pause
          end <- poll worker
          isNothing end @?= True
    , testCase "ends when its master's node is gone" $
        withMasterAndWorker (liftIO (forever pause)) $ \transport worker -> do
          -- By now the worker has the master's word that it is
          -- connected. (If it had not, it would try for 50 seconds, and
          -- the test would fail by its time limit.)
          pause
          closeTransport transport
          end <- wait worker
          end @?= MasterGone DiedDisconnect
    , testCase "starts programs that do not inherit its connections" $
        withMasterAndWorker (liftIO (forever pause)) $ \_ _ -> do
          pause
          descriptors <- readProcess "ls" ["-l", "/proc/self/fd"] ""
          let
            inherited =
              [ line
              | line <- lines descriptors
              , "socket:" `isInfixOf` line
              , (descriptor, "->" : _) <- [splitAtArrow (words line)]
              , descriptor `notElem` ["0", "1", "2"]
              ]
            splitAtArrow ws = case break (== "->") ws of
              (before, rest) -> (last ("" : before), rest)
          inherited @?= []
    , testCase "that is lost is replaced, and its use run again as it was the first time" $ do
        cancelLast <- newIORef (pure ())
        numErrors <- newIORef 0
        maskingStates <- newIORef []
        runProcessLocal defaultHostNameStrategy $
          withRemoteRunProcess (retryingLauncher cancelLast numErrors) $ \_ -> liftIO $ do
            state <- getMaskingState
            modifyIORef maskingStates (state :)
            isFirst <- (== 0) <$> readIORef numErrors
            when isFirst $ join (readIORef cancelLast)
        errors <- readIORef numErrors
        states <- readIORef maskingStates
        (errors, states) @?= (1, [Unmasked, Unmasked])
    , testCase "is not blamed for the loss of another one" $ do
        cancelOuter <- newIORef (pure ())
        cancelInner <- newIORef (pure ())
        outerErrors <- newIORef 0
        innerErrors <- newIORef 0
        runProcessLocal defaultHostNameStrategy $
          withRemoteRunProcess (retryingLauncher cancelOuter outerErrors) $ \_ ->
            withRemoteRunProcess (retryingLauncher cancelInner innerErrors) $ \_ -> liftIO $ do
              isFirst <- (== 0) <$> readIORef outerErrors
              when isFirst $ join (readIORef cancelOuter)
        errors <- (,) <$> readIORef outerErrors <*> readIORef innerErrors
        errors @?= (1, 0)
    , testCase "has a limited time to connect when it is started inside a job" $ do
        onNode <- workerLauncherWithRunCmd Nothing "/nowhere" (\_ -> pure ())
        onNode.connectionTimeout @?= Just timeForJobWorkerToConnect
        pool <- newPool (Map.singleton (LocalHost "node") 1)
        let onAnyNode = poolLauncher pool (Map.singleton (LocalHost "node") onNode) 1
        onAnyNode.connectionTimeout @?= Just timeForJobWorkerToConnect
    , testCase "can be cancelled while it is waited for, and no longer if it never connects" $
        withTestDir $ \dir -> withFakeSbatch dir $ withFakeScancel dir $ do
          serverState <- newServerState
          budget <- newTestBudget 100
          launcher <- testLauncherWithServer serverState budget defaultSbatchOptions
          let useWorker = runProcessLocal defaultHostNameStrategy $
                withWorker launcher { connectionTimeout = Just 1 } $ \_ _ -> pure ()
              waitUntilListed = do
                services <- listCancels serverState
                when (null services) $ threadDelay 10000 >> waitUntilListed
          withAsync useWorker $ \user -> do
            waitUntilListed
            waitCatch user >>= \case
              Left e | Just (_ :: WorkerConnectionTimeout) <- Catch.fromException e -> pure ()
              other -> assertFailure ("not the end of the time to connect: " <> show other)
          listCancels serverState >>= (@?= [])
    ]
  , testCase "a computation on a job's other node is not run again after an error of its own" $
      withTestDir $ \dir -> do
        runs <- newIORef (0 :: Int)
        let
          -- In place of srun: it drops the option --nodelist, and runs the command here.
          here = MkCommandLine
            { executable = "/bin/sh", arguments = ["-c", "shift 2; exec \"$@\"", "sh"] }
          config = NodeLauncherConfig
            { nodeLogDir       = fromString dir
            , nodeStaticConfig = defaultHyperionStaticConfig
                { commandTransport       = SRun here
                , nodeLauncherConnection =
                    MkConnectionAttempts { timeout = 20, attempts = AtMost 2 }
                }
            }
          neverConnects = (threadLauncher (error "it starts no thread"))
            { withLaunchedWorker = \_ _ go -> go (), connectionTimeout = Just 0.1 }
        result <- runProcessLocal defaultHostNameStrategy $ Catch.try $
          withNodeLauncher config (RemoteAddr "node") $ \case
            Nothing     -> liftIO $ assertFailure "no launcher"
            Just onNode -> do
              liftIO $ modifyIORef runs (+ 1)
              withWorker onNode $ \_ _ -> pure ()
              withWorker neverConnects $ \_ _ -> pure ()
        count <- readIORef runs
        case result of
          Left (_ :: WorkerConnectionTimeout) -> count @?= 1
          Right ()                            -> assertFailure "the error is lost"
  , testGroup "an external program"
    [ testCase "is started by the launcher, after the launcher's own arguments" $
        Program.mpiCommand mpirun OnePerTask tool ["--size", "512"] @?= MkCommand
          { program = "/opt/tool/bin/tool"
          , executable = "/opt/mpi/bin/mpirun"
          , arguments = ["--bind-to", "none", "/opt/tool/bin/tool", "--size", "512"]
          , environmentVariables = Map.fromList
              [("A", "of the program"), ("B", "of the launcher"), ("C", "of the program")]
          , launchRetry = Just MkLaunchRetry { launchFailedCode = 5, waits = [60, 120] }
          }
    , testCase "is started as a number of processes on each node in the launcher's words" $
        (Program.mpiCommand mpirun (PerNode 16) tool ["--size", "512"]).arguments
          @?= ["--bind-to", "none", "--npernode", "16", "/opt/tool/bin/tool", "--size", "512"]
    , testCase "is started as one process in the launcher's words" $
        (Program.mpiCommand mpirun Single tool ["--size", "512"]).arguments
          @?= ["--bind-to", "none", "-n", "1", "/opt/tool/bin/tool", "--size", "512"]
    , testCase "by itself is the program and its arguments" $
        Program.command tool ["--size", "512"] @?= MkCommand
          { program = "/opt/tool/bin/tool"
          , executable = "/opt/tool/bin/tool"
          , arguments = ["--size", "512"]
          , environmentVariables = Map.fromList [("A", "of the program"), ("C", "of the program")]
          , launchRetry = Nothing
          }
    , testCase "gets its variables in addition to the environment it is started in" $ do
        setEnv "HYPERION_TEST_INHERITED" "inherited"
        setEnv "HYPERION_TEST_REPLACED" "inherited"
        out <- Program.runReadingOutput
          (Program.command shWithVariables
            ["-c", "echo $HYPERION_TEST_INHERITED $HYPERION_TEST_OWN $HYPERION_TEST_REPLACED"])
          ""
        out @?= "inherited own own\n"
    , testCase "gets a variable that is not text as it is" $ do
        -- How GHC holds the byte E9, which is not UTF-8 by itself.
        out <- Program.runReadingOutput
          (Program.command shWithVariables ["-c", "printf %s \"$HYPERION_TEST_BYTES\""]) ""
          `withVariable` ("HYPERION_TEST_BYTES", "caf\xDCE9")
        out @?= ByteString.pack [0x63, 0x61, 0x66, 0xE9]
    , testCase "is stopped when its caller is" $
        withTestDir $ \dir -> do
          let waiting = Program.command sh
                ["-c", "echo $$ > \"$0\"; exec sleep 600", fromString (dir </> "pid")]
          stopped <- Timeout.timeout 1000000 (Program.run waiting)
          stopped @?= Nothing
          pid <- takeWhile (/= '\n') <$> readFile' (dir </> "pid")
          -- It is told to end, and that takes a moment.
          let gone tries = do
                running <- doesDirectoryExist ("/proc" </> pid)
                if running && tries > (0 :: Int)
                  then threadDelay 100000 >> gone (tries - 1)
                  else pure (not running)
          ended <- gone 50
          ended @?= True
    , testCase "without variables gets the environment it is started in" $ do
        setEnv "HYPERION_TEST_INHERITED" "inherited"
        out <- Program.runReadingOutput (Program.command sh ["-c", "echo $HYPERION_TEST_INHERITED"]) ""
        out @?= "inherited\n"
    , testCase "is run to its end, with arguments as they are given" $
        withTestDir $ \dir -> do
          printArgs <- writePrintArgs dir
          Program.run (Program.command sh
            ["-c", "\"$0\" \"$@\" > \"$OUT\"", fromString printArgs, "a b", "$c", ""])
            `withVariable` ("OUT", dir </> "out")
          out <- readFile' (dir </> "out")
          out @?= "a b\n$c\n\n"
    , testCase "that ends with a failure is reported with its exit code" $ do
        let failing = Program.command sh ["-c", "exit 3"]
        outcome <- try (Program.run failing)
        outcome @?= Left (Failed failing 3)
    , testCase "that its launcher cannot start is tried again after each wait, until it starts" $
        withTestDir $ \dir -> do
          let launcher = succeedingAtRun 3 (dir </> "runs") [0.01, 0.01, 0.01]
          out <- Program.runReadingOutput
            (Program.mpiCommand launcher OnePerTask (Program.program "/bin/echo") ["done"]) ""
          out @?= "done\n"
          runs <- readFile' (dir </> "runs")
          runs @?= "3\n"
    , testCase "that its launcher cannot start after the last wait is reported" $
        withTestDir $ \dir -> do
          let failing = Program.mpiCommand (succeedingAtRun 4 (dir </> "runs") [0.01, 0.01])
                OnePerTask (Program.program "/bin/echo") []
          outcome <- try (Program.run failing)
          outcome @?= Left (Failed failing 5)
          runs <- readFile' (dir </> "runs")
          runs @?= "3\n"
    , testCase "that its launcher started is not run again when it fails" $
        withTestDir $ \dir -> do
          let failing = Program.mpiCommand (succeedingAtRun 1 (dir </> "runs") [0.01, 0.01])
                OnePerTask sh ["-c", "exit 1"]
          outcome <- try (Program.run failing)
          outcome @?= Left (Failed failing 1)
          runs <- readFile' (dir </> "runs")
          runs @?= "1\n"
    , testCase "started by srun is tried again when Slurm refuses, and not when it fails" $
        withTestDir $ \dir -> do
          -- Stands in for srun: Slurm refuses the first time, and then the
          -- program is started.
          let srun = fromString (dir </> "srun")
              launcher = Program.srunLauncher (Program.program srun) [] [0.01, 0.01]
              failing = Program.mpiCommand launcher OnePerTask sh ["-c", "exit 1"]
          writeScript (dir </> "srun")
            [ "echo run >> '" <> dir </> "runs" <> "'"
            , "[ $(wc -l < '" <> dir </> "runs" <> "') -ge 2 ] || exit ${SLURM_EXIT_ERROR:-1}"
            , "exec \"$@\""
            ]
          outcome <- try (Program.run failing)
          outcome @?= Left (Failed failing 1)
          runs <- readFile' (dir </> "runs")
          runs @?= "run\nrun\n"
    , testCase "that ends with an exit code its caller expects is not run again, and the code is returned" $
        withTestDir $ \dir -> do
          let asking = Program.mpiCommand (succeedingAtRun 4 (dir </> "runs") [0.01, 0.01])
                OnePerTask (Program.program "/bin/echo") []
          exit <- Program.runExpecting [5] asking
          exit @?= ExitFailure 5
          runs <- readFile' (dir </> "runs")
          runs @?= "1\n"
    , testCase "that ends with another exit code than its caller expects fails as usual" $ do
        let failing = Program.command sh ["-c", "exit 3"]
        outcome <- try (Program.runExpecting [5] failing)
        outcome @?= Left (Failed failing 3)
    , testCase "that succeeds where its caller expects an exit code has succeeded" $ do
        exit <- Program.runExpecting [5] (Program.command sh ["-c", "exit 0"])
        exit @?= ExitSuccess
    , testCase "that cannot be started is not tried again" $ do
        let nowhere = MkMpiLauncher
              { program = Program.program "/nowhere/launcher"
              , arguments = []
              , perNodeOption = "--npernode"
              , totalOption = "-n"
              , launchRetry = Just MkLaunchRetry { launchFailedCode = 5, waits = [3600] }
              }
        -- If it were tried again, the test would fail by its time limit.
        outcome <- try (Program.run (Program.mpiCommand nowhere OnePerTask sh []))
        case outcome of
          Left (NotStarted _ _) -> pure ()
          _ -> assertFailure ("expected NotStarted, got " <> show outcome)
    , testCase "that cannot be started is reported" $ do
        outcome <- try (Program.run (Program.command (Program.program "/nowhere/tool") []))
        case outcome of
          Left (NotStarted _ _) -> pure ()
          _ -> assertFailure ("expected NotStarted, got " <> show outcome)
    , testCase "writes what it prints, errors included, to a handle that stays open" $
        withTestDir $ \dir -> do
          withFile (dir </> "log") WriteMode $ \h -> do
            Program.runWritingTo h (Program.command sh ["-c", "echo printed; echo an error >&2"])
            hPutStrLn h "written afterwards"
          out <- readFile' (dir </> "log")
          out @?= "printed\nan error\nwritten afterwards\n"
    , testCase "is given its input, and what it prints is returned" $ do
        out <- Program.runReadingOutput (Program.command (Program.program "/bin/cat") []) "two\nlines\n"
        out @?= "two\nlines\n"
    , testCase "may end without reading its input" $ do
        out <- Program.runReadingOutput (Program.command sh ["-c", "echo done"])
          (ByteString.replicate 10000000 120)
        out @?= "done\n"
    , testCase "whose output is read is reported when it fails" $ do
        let failing = Program.command sh ["-c", "echo partial; exit 4"]
        outcome <- try (Program.runReadingOutput failing "")
        outcome @?= Left (Failed failing 4)
    , testCase "is missing if its path is not absolute or no file there can be executed" $
        withTestDir $ \dir -> do
          writeFile (dir </> "not executable") ""
          let candidates = map Program.program
                [ "/bin/sh", "sh", "/nowhere/tool", fromString (dir </> "not executable")
                , fromString dir ]
          missing <- Program.findMissingPrograms candidates
          missing @?= drop 1 candidates
    , testCase "is the same after it is written and read back" $ do
        Aeson.decode (Aeson.encode shWithVariables) @?= Just shWithVariables
        Aeson.encode (Map.fromList [("NAME" :: OsString, 1 :: Int)]) @?= "{\"NAME\":1}"
        Binary.decode (Binary.encode shWithVariables) @?= shWithVariables
        Aeson.decode (Aeson.encode mpirun) @?= Just mpirun
    ]
  , testGroup "the command of a worker"
    [ testCase "runs the executable itself" $
        (testWorkerCommand testWorker).executable @?= "/bin/bfss-exe"
    , testCase "follows the arguments of the wrapper" $
        let wrapper = MkCommandLine
              { executable = "/usr/bin/numactl", arguments = ["--interleave=all"] }
        in hyperionWorkerCommand (Just wrapper) "/bin/bfss-exe" testWorker @?= MkCommandLine
          { executable = "/usr/bin/numactl"
          , arguments  =
              "--interleave=all" : "/bin/bfss-exe" : (testWorkerCommand testWorker).arguments
          }
    ]
  , testGroup "the executable that workers run"
    [ testCase "is a copy that is gone after the program, also after an error" $
        withTestDir $ \dir -> do
          seen <- newIORef Nothing
          result <- try @ErrorCall $
            withWorkerExecutable (defaultHyperionConfig (fromString dir)) (ProgramId "prog") $
            \copy -> do
              isThere <- doesFileExist (toString copy)
              writeIORef seen (Just (copy, isThere))
              throwIO (ErrorCall "the program failed") :: IO ()
          result @?= Left (ErrorCall "the program failed")
          readIORef seen >>= \case
            Nothing              -> assertFailure "the program was not run"
            Just (copy, isThere) -> do
              isThereLater <- doesFileExist (toString copy)
              (isThere, isThereLater) @?= (True, False)
    , testCase "is the one of the configuration, which stays" $
        withTestDir $ \dir -> do
          let configured = dir </> "exe"
              config = (defaultHyperionConfig (fromString dir))
                { hyperionCommand = Just (fromString configured) }
          writeFile configured ""
          path <- withWorkerExecutable config (ProgramId "prog") pure
          isThere <- doesFileExist configured
          (path, isThere) @?= (fromString configured, True)
    ]
  , testGroup "a file"
    [ testCase "is copied, moved to a new directory, and removed if it is there" $
        withTestDir $ \dir -> do
          let file name = fromString (dir </> name)
          writeFile (dir </> "a") "content"
          safeCopyFile "me" (file "a") (file "new/b")
          safeMoveFile "me" (file "new/b") (file "newer/c")
          content <- readFile' (dir </> "newer/c")
          left <- mapM (doesFileExist . (dir </>)) ["a", "new/b", "newer/c"]
          (content, left) @?= ("content", [True, False, True])
          removeFileIfExists (file "a")
          removeFileIfExists (file "a")
          doesFileExist (dir </> "a") >>= (@?= False)
    ]
  , testGroup "programs that are started by name"
    [ testCase "are listed with their descriptions" $ withTool $ \dir -> do
        run <- runPrograms "programs" dir ["list"]
        run.exitCode @?= ExitSuccess
        run.files @?= []
        lines run.output @?=
          [ "test-fails        Ends with an error"
          , "test-finishes     Ends without an error"
          , "test-spoils-data  Puts a file where its data directory was"
          , "test-waits        Does not end"
          ]
    , testCase "are shown with their settings and code, and are not started" $ withTool $ \dir -> do
        run <- runPrograms "programs" dir ["show", "test-fails"]
        run.exitCode @?= ExitSuccess
        run.files @?= []
        shown <- Aeson.throwDecodeStrictText (T.pack run.output)
        KeyMap.lookup "settings" shown @?= Just (Aeson.object ["numPoints" .= (3 :: Int)])
        KeyMap.lookup "site" shown @?= Just "test-site"
    , testCase "with a name that none has are refused, with similar names" $ withTool $ \dir ->
        forM_ [["master", "-p", "test-finished"], ["show", "test-finished"]] $ \arguments -> do
          run <- runPrograms "programs" dir arguments
          assertRefused run
          assertBool run.output ("test-finishes" `isInfixOf` run.output)
    , testCase "are refused if two have one name" $ withTool $ \dir ->
        forM_ [["master", "-p", "test-fails"], ["list"]] $ \arguments -> do
          run <- runPrograms "duplicates" dir arguments
          assertRefused run
          run.output @?= "More than one program is named test-finishes\n"
    , testCase "are refused if an external program is missing" $ withTestDir $ \dir -> do
        run <- runPrograms "programs" dir ["master", "-p", "test-finishes"]
        assertRefused run
        assertBool run.output ("cannot be run" `isInfixOf` run.output)
    , testCase "are looked for also by a part of their names" $ do
        programs <- either (assertFailure . show) pure (indexByName testPrograms)
        case findProgram programs "FINI" of
          Left unknown -> take 1 unknown.similarNames @?= ["test-finishes"]
          Right found  -> assertFailure (show found)
    ]
  , testGroup "the record of a run"
    [ testCase "that finishes says what was run, why, with what, and how it ended" $
        withTool $ \dir -> do
          run <- runPrograms "programs" dir
            ["master", "-p", "test-finishes", "--reason", "to see it"]
          run.exitCode @?= ExitSuccess
          record <- theRecord run
          forM_
            [ ("program", "test-finishes"), ("description", "Ends without an error")
            , ("reason", "to see it"), ("outcome", "finished"), ("site", "test-site")
            , ("settings", Aeson.object ["numPoints" .= (3 :: Int)]), ("continues", Aeson.Null)
            ] $ \(key, value) -> (key, KeyMap.lookup key record) @?= (key, Just value)
          forM_ ["start", "end"] $ \key ->
            assertBool (show key) (KeyMap.lookup key record `notElem` [Nothing, Just Aeson.Null])
          -- The commit, its uncommitted changes and the external program, but no variables.
          let text = show record
          forM_ ["abc", "+new", dir </> "tool"] $ \part -> assertBool part (part `isInfixOf` text)
          forM_ ["SECRET", "swordfish"] $ \part -> assertBool part (not (part `isInfixOf` text))
    , testCase "names the database that it continues from, by its absolute path" $ withTool $ \dir -> do
        first <- runPrograms "programs" dir ["master", "-p", "test-finishes"]
        database <- case filter (".sqlite" `isSuffixOf`) first.files of
          [file] -> pure file
          files  -> assertFailure (show files)
        -- The path is given as the user gives it, relative to where they are.
        self <- getExecutablePath
        let arguments = ["programs", dir, "master", "-p", "test-finishes", "-d", makeRelative dir database]
        (exitCode, out, err) <- readCreateProcessWithExitCode (proc self arguments) { cwd = Just dir } ""
        second <- getProgramsRun dir exitCode (out <> err)
        sort (map (KeyMap.lookup "continues") second.records) @?=
          [Just (Aeson.String (T.pack database)), Just Aeson.Null]
    , testCase "that fails says so, without the text of the error" $ withTool $ \dir -> do
        run <- runPrograms "programs" dir ["master", "-p", "test-fails"]
        run.exitCode @?= ExitFailure 1
        record <- theRecord run
        KeyMap.lookup "outcome" record @?= Just "failed"
        KeyMap.lookup "errorType" record @?= Just "ErrorCall"
        assertBool "the text" (not ("password" `isInfixOf` show record))
    , testCase "that is killed has no end" $ withTool $ \dir -> do
        self <- getExecutablePath
        let arguments = ["programs", dir, "master", "-p", "test-waits"]
        run <- withCreateProcess (proc self arguments) $ \_ _ _ process -> do
          waitUntil $ any ("-ran" `isSuffixOf`) . (.files) <$> getProgramsRun dir ExitSuccess ""
          getPid process >>= mapM_ (signalProcess sigKILL)
          exitCode <- waitForProcess process
          getProgramsRun dir exitCode ""
        run.exitCode @?= ExitFailure (-9)
        record <- theRecord run
        KeyMap.lookup "end" record @?= Just Aeson.Null
        KeyMap.lookup "outcome" record @?= Nothing
    , testCase "that cannot be written at the start stops the program" $ withTool $ \dir -> do
        writeFile (dir </> "data") ""
        run <- runPrograms "programs" dir ["master", "-p", "test-finishes"]
        run.exitCode @?= ExitFailure 1
        assertBool "ran" (not (any ("-ran" `isSuffixOf`) run.files))
    , testCase "that cannot be completed does not make the program fail" $ withTool $ \dir -> do
        run <- runPrograms "programs" dir ["master", "-p", "test-spoils-data"]
        run.exitCode @?= ExitSuccess
        length run.records @?= 0
    , testCase "says it if the build did not write down the code" $ do
        let fields = programDescription (clusterProgram "p" "" () (const (pure ())))
              NotRecorded Map.empty
        lookup "site" fields @?= Just Aeson.Null
        lookup "code" fields @?= Just "not recorded when the executable was built"
    ]
  , testCase "the nodes of a job are what scontrol makes of Slurm's list" $
      withTestDir $ \dir -> do
        writeScript (dir </> "scontrol")
          ["[ \"$*\" = 'show hostnames exp-1-[01-02]' ] && printf 'exp-1-01\\nexp-1-02\\n'"]
        path <- getEnv "PATH"
        setEnv "SLURM_JOB_NODELIST" "exp-1-[01-02]"
        nodes <- withPath (dir <> ":" <> path) getJobNodes
        nodes @?= ["exp-1-01", "exp-1-02"]
        setEnv "SLURM_JOB_NODELIST" "something else"
        withPath (dir <> ":" <> path) (try getJobNodes) >>= \case
          Left (ScontrolFailed _) -> pure ()
          other                   -> assertFailure (show other)
  , testCase "what is to be tried at most once, or 0 times, is tried once" $
      forM_ [0, 1] $ \most -> do
        tries <- newIORef (0 :: Int)
        result <- try $ retryRepeated (AtMost most) (try @ErrorCall) $ do
          modifyIORef tries (+ 1)
          throwIO (ErrorCall "no luck") :: IO ()
        count <- readIORef tries
        (result, count) @?= (Left (ErrorCall "no luck"), 1)
  ]
  where
    testWorker = exampleWorker (ServiceId "svc") "w.log"
    sh = Program.program "/bin/sh"
    shWithVariables = MkProgram
      { executable = "/bin/sh"
      , environmentVariables = Map.fromList
          [("HYPERION_TEST_OWN", "own"), ("HYPERION_TEST_REPLACED", "own")]
      }
    tool = MkProgram
      { executable = "/opt/tool/bin/tool"
      , environmentVariables = Map.fromList [("A", "of the program"), ("C", "of the program")]
      }
    mpirun = MkMpiLauncher
      { program = MkProgram
          { executable = "/opt/mpi/bin/mpirun"
          , environmentVariables = Map.fromList [("A", "of the launcher"), ("B", "of the launcher")]
          }
      , arguments = ["--bind-to", "none"]
      , perNodeOption = "--npernode"
      , totalOption = "-n"
      , launchRetry = Just MkLaunchRetry { launchFailedCode = 5, waits = [60, 120] }
      }
    -- A launcher that counts its runs in the file, fails with exit code 5
    -- before the given run, and from then on starts the program.
    succeedingAtRun n file waits = MkMpiLauncher
      { program = MkProgram
          { executable = "/bin/sh"
          , environmentVariables = Map.fromList
              [("RUNS", fromString file), ("SUCCEED_AT", fromString (show (n :: Int)))]
          }
      , arguments =
          [ "-c"
          , "n=$(($(cat \"$RUNS\" 2>/dev/null || echo 0) + 1)); echo $n > \"$RUNS\"; \
            \[ $n -ge $SUCCEED_AT ] || exit 5; exec \"$@\""
          , "sh"
          ]
      , perNodeOption = "--npernode"
      , totalOption = "-n"
      , launchRetry = Just MkLaunchRetry { launchFailedCode = 5, waits = waits }
      }
    -- Runs the action with the variable set in this process.
    go `withVariable` (name, value) = setEnv name value >> go
    -- The fifteen states of @man sacct@, "JOB STATE CODES" (Slurm 23.11).
    statesNotEnded = ["PENDING", "RUNNING", "SUSPENDED", "REQUEUED", "RESIZING"]
    statesEnded =
      [ "COMPLETED", "FAILED", "TIMEOUT", "CANCELLED", "NODE_FAIL", "PREEMPTED", "OUT_OF_MEMORY"
      , "BOOT_FAIL", "DEADLINE", "REVOKED" ]
