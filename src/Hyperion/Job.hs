{-# LANGUAGE DeriveAnyClass        #-}
{-# LANGUAGE DerivingStrategies    #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase            #-}
{-# LANGUAGE OverloadedRecordDot   #-}
{-# LANGUAGE OverloadedStrings     #-}
{-# LANGUAGE StaticPointers        #-}
{-# LANGUAGE TypeFamilies          #-}

module Hyperion.Job where

import Control.Distributed.Process (Process, spawnLocal)
import Control.Lens                (lens)
import Control.Monad               (void, when)
import Control.Monad.Catch         (Exception, throwM, try)
import Control.Monad.IO.Class      (MonadIO, liftIO)
import Control.Monad.Reader        (ReaderT, asks, local, runReaderT)
import Control.Monad.Trans         (lift)
import Control.Monad.Trans.Cont    (ContT (..), evalContT)
import Data.Binary                 (Binary)
import Data.IORef                  (newIORef, readIORef, writeIORef)
import Data.List                   (isPrefixOf)
import Data.Map                    (Map)
import Data.Map                    qualified as Map
import Data.Maybe                  (isNothing)
import Data.Typeable               (Typeable)
import Hyperion.Cluster            (Cluster, ClusterEnv (..),
                                    HasProgramInfo (..), ProgramInfo (..),
                                    dbConfigFromProgramInfo)
import Hyperion.CommandLine        (CommandLine)
import Hyperion.Config             (HyperionStaticConfig (..),
                                    defaultHyperionStaticConfig,
                                    timeForJobWorkerToConnect)
import Hyperion.Database           qualified as DB
import Hyperion.HasWorkers         (HasWorkerLauncher (..), remoteEval,
                                    withRemoteRun)
import Hyperion.Log                qualified as Log
import Hyperion.OsPath             (OsPath, dropExtension, (<.>), (</>))
import Hyperion.ProgramId          (ProgramId (..))
import Hyperion.Remote             (runProcessLocalWithRT)
import Hyperion.ServiceId          (ServiceId, serviceIdToOsString,
                                    serviceIdToText)
import Hyperion.Slurm              (JobId (..))
import Hyperion.Slurm              qualified as Slurm
import Hyperion.Static             (Closure, Static (..), cAp, cPure)
import Hyperion.Util               (ConnectionAttempts (..), myExecutable,
                                    retryRepeated, runCmdLocalAsync,
                                    runCmdLocalLog)
import Hyperion.Worker             (RemoteProcessRunner, Service (..),
                                    WorkerConnectionTimeout,
                                    WorkerLauncher (..), getWorkerStaticConfig,
                                    initWorkerRemoteTable,
                                    mkSerializableClosureProcess, runWorker,
                                    withRemoteRunProcess)
import Hyperion.WorkerCommand      (WorkerArguments (..), hyperionWorkerCommand)
import Hyperion.WorkerCpuPool      (NumCPUs, SSHError, WorkerAddr,
                                    WorkerCpuPool)
import Hyperion.WorkerCpuPool      qualified as WCP
import System.Environment          (getEnvironment)

-- * General comments
-- $
-- In this module we define the 'Job' monad. It is nothing more than 'Process'
-- together with 'JobEnv' environment.
--
-- The 'JobEnv' environment represents the environment of a job running under
-- @SLURM@. We should think about a computation in 'Job' as being run on a
-- node allocated for the job by @SLURM@ and running remote computations on the
-- resources allocated to the job. The 'JobEnv' environment
-- contains
--
--     * information about the master program that scheduled the job,
--     * information about the database used for recording results of the calculations,
--     * number of CPUs available per node, as well as the number of CPUs to
--       use for remote computations spawned from the 'Job' computation ('jobTaskCpus'),
--     * 'jobTaskNode', the node on which a remote computation gets its worker. Usually
--       it is the one with the most free CPUs, where 'jobTaskCpus' CPUs are then
--       allocated for the worker,
--     * when the job started and when @SLURM@ ends it ('jobPeriod').
--
-- The common usecase is that the 'Job' computation is spawned from a 'Cluster'
-- calculation on login node via, e.g., 'remoteEvalJob' (which acquires job
-- resources from @SLURM@). The 'Job' computation then manages the job resources
-- and runs remote computations in the allocation via, e.g., 'Hyperion.HasWorkers.remoteEval'.

-- * Documentation
-- $

type LauncherMap = Map WorkerAddr (WorkerLauncher JobId)

-- | The environment type for 'Job' monad.
data JobEnv = JobEnv
  { -- | 'DB.DatabaseConfig' for the database to use
    jobDatabaseConfig    :: DB.DatabaseConfig
    -- | Number of CPUs available on each node in the job. In Slurm it is the number of
    -- tasks per node: a task is taken to be a CPU.
  , jobNodeCpus          :: NumCPUs
    -- | Number of CPUs to use for running remote functions
  , jobTaskCpus          :: NumCPUs
    -- | 'ProgramInfo' inherited from the master
  , jobProgramInfo       :: ProgramInfo
    -- | The node for remote functions
  , jobTaskNode          :: TaskNode
    -- | The global static configuration
  , jobStaticConfig      :: HyperionStaticConfig
    -- | A WorkerCpuPool that keeps track of the number of available
    -- cores on each node
  , jobWorkerCpuPool     :: WorkerCpuPool
    -- | A collection of WorkerLauncher's, one for each node
  , jobWorkerLauncherMap :: LauncherMap
    -- | When the Slurm job started and when it ends, if the job runs in
    -- Slurm and Slurm says
  , jobPeriod            :: Maybe Slurm.JobPeriod
  }

-- | Where a job runs a remote function.
data TaskNode
  = -- | It waits until 'jobTaskCpus' CPUs are free on one node, and they
    -- are taken from the 'jobWorkerCpuPool' while it runs.
    NodeWithMostFreeCpus
  | -- | One of the nodes of 'jobWorkerLauncherMap'. Its free CPUs are not
    -- looked at.
    OnNode WorkerAddr
  deriving stock (Eq, Show)

instance HasProgramInfo JobEnv where
  toProgramInfo = jobProgramInfo

-- | Configuration for 'withNodeLauncher'.
data NodeLauncherConfig = NodeLauncherConfig
  {
    -- | The directory to which the workers shall log.
    nodeLogDir       :: OsPath
    -- | Provides 'commandTransport', 'nodeLauncherConnection' and
    -- 'workerWrapper'.
  , nodeStaticConfig :: HyperionStaticConfig
  }

-- | Make 'JobEnv' an instance of 'DB.HasDB'.
instance DB.HasDB JobEnv where
  dbConfigLens = lens get set
    where
      get = jobDatabaseConfig
      set cfg databaseConfig' = cfg { jobDatabaseConfig = databaseConfig' }

-- | Make 'JobEnv' an instance of 'HasWorkerLauncher'. The 'WorkerLauncher' returned
-- by 'toWorkerLauncher' launches workers where 'jobTaskNode' says.
--
-- This makes 'Job' an instance of 'HasWorkers' and gives us access to functions in
-- "Hyperion.HasWorkers".
instance HasWorkerLauncher JobEnv where
  toWorkerLauncher env = case env.jobTaskNode of
    NodeWithMostFreeCpus ->
      poolLauncher env.jobWorkerCpuPool env.jobWorkerLauncherMap env.jobTaskCpus
    OnNode addr -> env.jobWorkerLauncherMap Map.! addr

-- | 'Job' monad is simply 'Process' with 'JobEnv' environment.
type Job = ReaderT JobEnv Process

-- | Changses 'jobTaskCpus' in 'JobEnv'
setTaskCpus :: NumCPUs -> JobEnv -> JobEnv
setTaskCpus n cfg = cfg { jobTaskCpus = n }

-- | Given a 'WorkerCpuPool', a collection of 'WorkerLauncher's for
-- several nodes, and a number of CPUs, define a withLaunchedWorker
-- that determines which node has the available resources (and is
-- least busy) and launches a worker on that node.
poolLauncher
  :: WorkerCpuPool
  -> LauncherMap
  -> NumCPUs
  -> WorkerLauncher JobId
poolLauncher workerCpuPool launcherMap nCpus = WorkerLauncher
  { withLaunchedWorker = \logFile service goJobId ->
      WCP.withWorkerAddr workerCpuPool nCpus $ \addr ->
      withLaunchedWorker (launcherMap Map.! addr) logFile service goJobId
    -- The launchers of a job's nodes all log to one directory.
  , logPath           = (snd (Map.findMin launcherMap)).logPath
  , connectionTimeout = Just timeForJobWorkerToConnect
  , onRemoteError     = \e _ -> throwM e
  , whileCancellable  = \_ _ go -> go
  , launchLogLevel    = Log.Debug
  }

-- | Runs the 'Job' monad assuming we are inside a SLURM job. In
-- practice it just fills in the environment 'JobEnv' and calls
-- 'runReaderT'. The environment is mostly constructed from @SLURM@
-- environment variables and 'ProgramInfo'. The exceptions to these
-- are 'jobTaskCpus', which is set to @'NumCPUs' 1@, and
-- 'jobTaskNode', which is 'NodeWithMostFreeCpus'.
-- The log file has the form \"\/a\/b\/c\/progid\/serviceid.log\"
-- . The log directory for the node is obtained by dropping
-- the .log extension: \"\/a\/b\/c\/progid\/serviceid\"
-- We are assuming that the remote table for 'Process' contains
-- the static configuration as initialized by 'initWorkerRemoteTable'
runJobSlurm :: ProgramInfo -> Job a -> Process a
runJobSlurm programInfo go = do
  environment <- liftIO getEnvironment
  Log.info "Slurm's variables" (filter (("SLURM_" `isPrefixOf`) . fst) environment)
  dbConfig <- liftIO $ dbConfigFromProgramInfo programInfo
  nodes <- liftIO WCP.getSlurmAddrs
  nodeCpus <- liftIO Slurm.getNTasksPerNode
  period <- liftIO Slurm.lookupJobPeriod
  when (isNothing period) $ Log.textAt Log.Warn
    "Slurm does not say when this job ends (SLURM_JOB_START_TIME, SLURM_JOB_END_TIME), \
    \so its computation has no deadline"
  maybeLogFile <- Log.getLogFile
  staticConfig <- getWorkerStaticConfig
  let
    nodeLauncherConfig = NodeLauncherConfig
      { nodeLogDir = case maybeLogFile of
          Just logFile -> dropExtension logFile
          -- Fallback case for when Log.redirectToFile has not been
          -- called. This should never happen.
          Nothing      -> programLogDir programInfo </> "workers" </> "workers"
      , nodeStaticConfig = staticConfig
      }
  withLauncherMap nodeLauncherConfig nodes $ \launcherMap -> do
    let addrs = Map.keys launcherMap
    workerCpuPool <- liftIO (WCP.newPoolFromSlurmEnv addrs)
    let
      cfg = JobEnv
        { jobDatabaseConfig    = dbConfig
        , jobNodeCpus          = nodeCpus
        , jobTaskCpus          = 1
        , jobTaskNode          = NodeWithMostFreeCpus
        , jobProgramInfo       = programInfo
        , jobStaticConfig      = staticConfig
        , jobWorkerCpuPool     = workerCpuPool
        , jobWorkerLauncherMap = launcherMap
        , jobPeriod            = period
        }
    runReaderT go cfg

dummyProgramInfo :: ProgramInfo
dummyProgramInfo = ProgramInfo
  { programId       = ProgramId "test"
  , programDatabase = "test.sqlite"
  , programLogDir   = "test_logs"
  , programDataDir  = "test_data"
  }

-- | Runs the 'Job' locally in IO without using any information from a
-- SLURM environment, with some basic default settings. This function
-- is provided primarily for testing. Logs go to 'stderr'. As in a worker,
-- 'getWorkerStaticConfig' returns the given 'HyperionStaticConfig'.
runJobLocal :: HyperionStaticConfig -> ProgramInfo -> Job a -> IO a
runJobLocal staticConfig programInfo go =
  runProcessLocalWithRT (hostNameStrategy staticConfig)
    (initWorkerRemoteTable staticConfig Nothing) $ do
  dbConfig <- liftIO $ dbConfigFromProgramInfo programInfo
  workerCpuPool <- liftIO $ WCP.newPool Map.empty
  let
    localNode = WCP.LocalHost "localhost"
    localLauncher = WorkerLauncher
      -- The worker is a thread of this process, and logs where it does.
      { withLaunchedWorker = \_ service goJobId -> do
          _ <- spawnLocal (void (runWorker service))
          goJobId (JobName (serviceIdToText service.serviceId))
      , logPath           = workerLogPath (programLogDir programInfo)
      , connectionTimeout = Nothing
      , onRemoteError     = \e _ -> throwM e
      , whileCancellable  = \_ _ go -> go
      , launchLogLevel    = Log.Debug
      }
  runReaderT go $ JobEnv
    { jobDatabaseConfig    = dbConfig
    , jobNodeCpus          = 1
    , jobTaskCpus          = 1
    , jobTaskNode          = OnNode localNode
    , jobProgramInfo       = programInfo
    , jobStaticConfig      = staticConfig
    , jobWorkerCpuPool     = workerCpuPool
    , jobWorkerLauncherMap = Map.singleton localNode localLauncher
    , jobPeriod            = Nothing
    }

-- | Run the 'Job' locally in 'IO' with dummy settings for the
-- ProgramInfo and defaults for HyperionStaticConfig. NB: This might
-- result in errors if the process tries to access the database.
runJobLocal' :: Job a -> IO a
runJobLocal' = runJobLocal defaultHyperionStaticConfig dummyProgramInfo

-- | 'WorkerLauncher' that uses the supplied command runner to launch
-- workers. They have 'timeForJobWorkerToConnect'. Uses the
-- 'ServiceId' supplied to 'withLaunchedWorker' to construct 'JobId'
-- (through 'JobName').  The supplied 'OsPath' is used as log
-- directory for the worker, with the log file name derived from
-- 'ServiceId'. The supplied wrapper is the @workerWrapper@ of
-- 'HyperionStaticConfig'.
workerLauncherWithRunCmd
  :: MonadIO m
  => Maybe CommandLine
  -> OsPath
  -> (CommandLine -> Process ())
  -> m (WorkerLauncher JobId)
workerLauncherWithRunCmd wrapper logDir runCmd = liftIO $ do
  hyperionExec <- myExecutable
  logThreshold <- Log.getThreshold
  pure $ WorkerLauncher
    { withLaunchedWorker = \logFile service goJobId -> do
        runCmd $ hyperionWorkerCommand wrapper hyperionExec MkWorkerArguments
          { service = service, logFile = logFile, logThreshold = logThreshold }
        goJobId (JobName (serviceIdToText service.serviceId))
    , logPath           = workerLogPath logDir
    , connectionTimeout = Just timeForJobWorkerToConnect
    , onRemoteError     = \e _ -> throwM e
    , whileCancellable  = \_ _ go -> go
    , launchLogLevel    = Log.Debug
    }

-- | The log file of a worker that logs to the given directory.
workerLogPath :: OsPath -> ServiceId -> OsPath
workerLogPath logDir serviceId = logDir </> serviceIdToOsString serviceId <.> "log"

-- | Runs the continuation with a 'WorkerLauncher' that launches workers
-- on the node at the given 'WorkerAddr', or with 'Nothing' if the
-- command transport fails. The launcher is
-- derived from 'workerLauncherWithRunCmd', where command runner is
-- either local shell (if 'WorkerAddr' is 'LocalHost') or a
-- 'RemoteFunction' that runs the local shell on 'WorkerAddr' via
-- 'withRemoteRunProcess' and related functions (if 'WorkerAddr' is
-- 'RemoteAddr').
--
-- Note that the process of launching a worker on the remote node will
-- actually spawn an \"utility\" worker there that will launch all new
-- workers in the continuation.  This utility worker will have its log
-- in the log dir, identified by some random 'ServiceId' and put
-- messages like \"Running command ...\".
--
-- The reason that utility workers are used on each Job node is to
-- minimize the number of calls to the command transport (@ssh@ or
-- @srun@). The naive way to launch workers in the 'Job' monad would
-- be to determine what node they should be run on, and run the
-- hyperion worker command via the command transport. Unfortunately,
-- many clusters have flakey configurations that start throwing errors
-- if e.g. @ssh@ is called too many times in quick succession. @ssh@
-- also has to perform authentication. Experience shows that @srun@ is
-- also not a good solution to this problem, since @srun@ talks to
-- @SLURM@ to manage resources and this can take a long time,
-- affecting performance. Instead, we use the command transport
-- exactly once to each node in the Job (besides the head node), and
-- start utility workers there. These workers can then communicate
-- with the head node via the usual machinery of @hyperion@ ---
-- effectively, we keep a connection open to each node so that we no
-- longer have to use the command transport.
--
-- A utility worker that does not connect is started again as
-- 'nodeLauncherConnection' says. The continuation is run once: an error
-- in it is thrown to the caller, whatever its type.
withNodeLauncher
  :: NodeLauncherConfig
  -> WorkerAddr
  -> (Maybe (WorkerLauncher JobId) -> Process a)
  -> Process a
withNodeLauncher cfg workerAddr go = case workerAddr of
  WCP.RemoteAddr addr -> do
    remoteLauncher <-
      workerLauncherWithRunCmd staticCfg.workerWrapper cfg.nodeLogDir
      (liftIO . WCP.remoteRunCmd addr staticCfg.commandTransport)
    hasConnected <- liftIO $ newIORef False
    let
      connection = staticCfg.nodeLauncherConnection
      -- Catches an error of the connection. One that comes later is the
      -- continuation's, even if it has the same type: the continuation can
      -- start workers of its own.
      tryToConnect :: Exception e => Process b -> Process (Either e b)
      tryToConnect action = try action >>= \case
        Right result -> pure (Right result)
        Left e       -> do
          isLater <- liftIO $ readIORef hasConnected
          if isLater then throwM e else pure (Left e)
    eitherResult <-
      tryToConnect @SSHError $
      retryRepeated connection.attempts (tryToConnect @WorkerConnectionTimeout) $
      withRemoteRunProcess remoteLauncher { connectionTimeout = Just connection.timeout } $
      \remoteRunNode -> do
        liftIO $ writeIORef hasConnected True
        let
          runCmdOnNode cmd = do
            scp <- mkSerializableClosureProcess closureDict $ pure $
              static (liftIO . runCmdLocalLog) `cAp` cPure cmd
            remoteRunNode scp
        launcher <- workerLauncherWithRunCmd staticCfg.workerWrapper cfg.nodeLogDir runCmdOnNode
        go (Just launcher)
    case eitherResult of
      Right result -> return result
      Left err -> do
        Log.warn "Couldn't start launcher" err
        go Nothing
  WCP.LocalHost _ -> do
    launcher <-
      workerLauncherWithRunCmd staticCfg.workerWrapper cfg.nodeLogDir (liftIO . runCmdLocalAsync)
    go (Just launcher)
  where
    staticCfg = cfg.nodeStaticConfig

-- | Starts NodeLauncher's for each node and builds a 'LauncherMap' to
-- pass to the continuation.
withLauncherMap
  :: NodeLauncherConfig
  -> [WorkerAddr]
  -> (LauncherMap -> Process a)
  -> Process a
withLauncherMap cfg workerAddrs go = evalContT $ do
  launchers <- mapM (ContT . withNodeLauncher cfg) workerAddrs
  let launcherMap = Map.fromList [ (addr, launcher) | (addr, Just launcher) <- zip workerAddrs launchers ]
  Log.info "Started worker launchers at" (Map.keys launcherMap)
  lift $ go launcherMap

-- | A Slurm job that has started, and computes what it is given by 'evalInJob'.
newtype RunningJob = MkRunningJob RemoteProcessRunner

-- | Submits a job, waits until it has started, and runs the action with it. The job
-- ends when the action does.
--
-- If a computation in the job fails, or the job is lost, the action stops there and
-- the job is given up, with whatever else it was to compute. As for any
-- 'Hyperion.Worker.RemoteError', the program then waits until someone asks for a
-- retry, and runs the action again from its beginning, with a new job. So the action
-- has to find out itself what was already computed.
--
-- The action may use other jobs too. But the job keeps its place under the limit on
-- jobs in the queue, and its share of the budget, until the action ends: if there is
-- no room for the other job beside it, the program waits forever.
withJob :: (RunningJob -> Cluster a) -> Cluster a
withJob go = withRemoteRun $ \runInJob -> go (MkRunningJob runInJob)

-- | Runs a computation in the job, and waits for its result. One at a time: each
-- computation uses all CPUs of the job. Each starts its own helper worker on every
-- other node of the job, which takes time if there are many small computations.
evalInJob
  :: (Static (Binary b), Typeable b)
  => RunningJob
  -> Closure (Job b)
  -> Cluster b
evalInJob (MkRunningJob runInJob) computation = do
  programInfo <- asks clusterProgramInfo
  lift $ runInJob =<< mkSerializableClosureProcess closureDict
    (pure (static runJobSlurm `cAp` cPure programInfo `cAp` computation))

-- | Runs one computation in a job of its own. The closure is made once the job has
-- started, and made again for another job after an error.
remoteEvalJobM
  :: (Static (Binary b), Typeable b)
  => Cluster (Closure (Job b))
  -> Cluster b
remoteEvalJobM getComputation = withJob $ \job -> getComputation >>= evalInJob job

remoteEvalJob
  :: (Static (Binary b), Typeable b)
  => Closure (Job b)
  -> Cluster b
remoteEvalJob = remoteEvalJobM . pure

-- | Evaluate the given process remotely on the best available node,
-- using the given number of CPUs on that node.
remoteEvalWithCPUs
  :: (Static (Binary b), Typeable b)
  => NumCPUs
  -> Closure (Process b)
  -> Job b
remoteEvalWithCPUs nCpus closure =
  local (setTaskCpus nCpus) $
  remoteEval closure

-- | Evaluate the given 'Closure' at the given 'WorkerAddr', bypassing
-- the 'WorkerCpuPool'.
--
-- WARNING: This function is only appropriate in an algorithm that
-- does its own manual resource management. Because it bypasses the
-- 'WorkerCpuPool', it can lead to over/undersubscription of resources
-- if mixed with the usual remoteEval that uses a pool-based launcher.
remoteEvalOnWorker
  :: (Static (Binary b), Typeable b)
  => WorkerAddr
  -> Closure (Process b)
  -> Job b
remoteEvalOnWorker addr closure =
  local (\env -> env { jobTaskNode = OnNode addr }) $
  remoteEval closure

-- | Same as 'remoteEvalOnWorker', but with a custom function to specify log path.
remoteEvalOnWorkerWithCustomLog
  :: (Static (Binary b), Typeable b)
  => (ServiceId -> OsPath)
  -> WorkerAddr
  -> Closure (Process b)
  -> Job b
remoteEvalOnWorkerWithCustomLog toLogPath addr closure =
  local (\env -> env
          { jobWorkerLauncherMap =
              Map.adjust (\launcher -> launcher { logPath = toLogPath }) addr
                env.jobWorkerLauncherMap
          }) $
  remoteEvalOnWorker addr closure
