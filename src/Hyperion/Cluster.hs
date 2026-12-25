{-# LANGUAGE DeriveAnyClass      #-}
{-# LANGUAGE DerivingStrategies  #-}
{-# LANGUAGE LambdaCase          #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE RecordWildCards     #-}
{-# LANGUAGE StaticPointers      #-}
{-# LANGUAGE TypeFamilies        #-}

module Hyperion.Cluster where

import Control.Distributed.Process      (Process)
import Control.Distributed.Process.Node (initRemoteTable)
import Control.Lens                     (lens)
import Control.Monad.Catch              (MonadCatch, bracketOnError, try)
import Control.Monad.IO.Class           (MonadIO, liftIO)
import Control.Monad.Reader             (MonadReader, ReaderT, asks, runReaderT)
import Data.Aeson                       (FromJSON, ToJSON)
import Data.Binary                      (Binary)
import Data.Constraint                  (Dict (..))
import Data.Maybe                       (fromMaybe)
import Data.Text                        qualified as Text
import Data.Time.Clock                  (NominalDiffTime)
import Data.Typeable                    (Typeable)
import GHC.Generics                     (Generic)
import Hyperion.Command                 (hyperionWorkerCommand)
import Hyperion.Config                  (HyperionConfig (..),
                                         HyperionStaticConfig (..),
                                         newDatabasePath, timedProgramDir)
import Hyperion.Database                qualified as DB
import Hyperion.HasWorkers              (HasWorkerLauncher (..))
import Hyperion.LockMap                 (LockMap, newLockMap, registerLockMap)
import Hyperion.Log                     qualified as Log
import Hyperion.ObjectId                (getObjectId, objectIdToOsString)
import Hyperion.OsPath                  (OsPath, (<.>), (</>))
import Hyperion.OsString                (OsString, toText)
import Hyperion.ProgramId               (ProgramId, newProgramId,
                                         programIdToOsString)
import Hyperion.Remote                  (runProcessLocalWithRT)
import Hyperion.Server                  (ServerState)
import Hyperion.Server                  qualified as Server
import Hyperion.ServiceId               (ServiceId, serviceIdToOsString,
                                         serviceIdToText)
import Hyperion.Slurm                   (JobId (..), SbatchError,
                                         SbatchOptions (..), sbatchCommand)
import Hyperion.Slurm                   qualified as Slurm
import Hyperion.Slurm.Budget            (Budget, jobSize, submitWithin)
import Hyperion.Slurm.JobId             (JobNumber, jobNumberText)
import Hyperion.Slurm.Scancel           (ScancelError, scancel)
import Hyperion.Static                  (Static (..))
import Hyperion.TokenPool               (TokenPool, newTokenPool, withToken)
import Hyperion.Util                    (emailError, retryExponential,
                                         savedExecutable)
import Hyperion.Worker                  (RemoteError (..), Service (..),
                                         WorkerLauncher (..),
                                         registerMasterNodeId)
import System.Directory.OsPath          (createDirectoryIfMissing)

-- * General comments
-- $
-- In this module we define the 'Cluster' monad. It is nothing more than a
-- 'Process' with an environment 'ClusterEnv'.
--
-- The 'ClusterEnv' environment contains information about
--
--     * the 'ProgramId' of the current run,
--     * the paths to database and log/data directories that we should use,
--     * options to use when using @sbatch@ to spawn cluster jobs,
--     * data equivalent to 'DB.DatabaseConfig' to handle the database,
--     * a 'WorkerLauncher' to launch remote workers. More precisely, a function
--       'clusterWorkerLauncher' that takes 'SbatchOptions' and 'ProgramInfo' to
--       produce a 'WorkerLauncher'.
--
-- A 'ClusterEnv' may be initialized with 'Hyperion.Config.newClusterEnv', which
-- use 'slurmWorkerLauncher' to initialize 'clusterWorkerLauncher'. In this
-- scenario the 'Cluster' monad will operate in the following way. It will perform
-- the calculations in the master process until some remote function is invoked,
-- typically through 'Hyperion.HasWorkers.remoteEval', at which point it will
-- use @sbatch@ and the current 'SbatchOptions' to allocate a new job and then
-- it will run a single worker in that allocation.
--
-- This has the following consequences.
--
--     * Each time 'Cluster' runs a remote function, it will schedule
--       a new job with @SLURM@. If you run a lot of small remote
--       functions (e.g., using "Hyperion.Concurrently") in 'Cluster'
--       monad, it means that you will schedule a lot of small jobs
--       with @SLURM@. If your cluster's scheduling prioritizes small
--       jobs, this may be a fine mode of operation (for example, this
--       was the case on the now-defunct @Hyperion@ cluster at IAS).
--       More likely though, it will lead to your jobs pending and the
--       computation running slowly, especially if the remote
--       functions are not run at the same time, but new ones are run
--       when old ones finish (for example, if you try to perform a
--       lot of parallel binary searches). For such cases
--       'Hyperion.Job.Job' monad should be used.
--     * One should use 'Hyperion.Slurm.Sbatch.nodes' greater than 1
--       if either: (1) The job runs an external program that uses MPI
--       or something similar and therefore can access all of the
--       resources allocated by @SLURM@, or (2) the remote function
--       spawns new @hyperion@ workers using the 'Job' monad.  If your
--       remote function does spawn new workers, then it may make
--       sense to use 'Hyperion.Slurm.Sbatch.nodes' greater than 1,
--       but your remote function needs to take into account the fact
--       that the nodes are already allocated. For example, from the
--       'Cluster' monad, we can run a remote computation in the
--       'Job', allocating it more than 1 node. The 'Job' computation
--       will automagically detect the nodes available to it, the
--       number of CPUs on each node, and will create a
--       'WorkerCpuPool' that will manage these resources
--       independently of @SLURM@. One can then run remote functions
--       on these resources from the 'Job' computation without having
--       to wait for @SLURM@ scheduling. See "Hyperion.Job" for
--       details.
--
-- The common usecase is that a 'Cluster' computation is ran on the login node.
-- It then schedules a job with a bunch or resources with @SLURM@. When the job
-- starts, a 'Job' calculation runs on one of the allocated nodes. It then spawns
-- 'Process' computations on the resources available to the job, which it manages
-- via 'Hyperion.WorkerCpuPool.WorkerCpuPool'.
--
-- Besides the 'Cluster' monad, this module defines 'slurmWorkerLauncher' and
-- some utility functions for working with 'ClusterEnv' and 'ProgramInfo', along
-- with a few others.


-- * Documentation
-- $

-- | Type containing information about our program
data ProgramInfo = ProgramInfo
  { programId       :: ProgramId
  , programDatabase :: OsPath
  , programLogDir   :: OsPath
  , programDataDir  :: OsPath
  } deriving (Eq, Ord, Show, Generic, Binary, FromJSON, ToJSON)

instance Static (Binary ProgramInfo) where closureDict = static Dict

-- | The environment for 'Cluster' monad.
data ClusterEnv = ClusterEnv
  { clusterWorkerLauncher  :: SbatchOptions -> ProgramInfo -> WorkerLauncher JobId
  , clusterProgramInfo     :: ProgramInfo
  , clusterJobOptions      :: SbatchOptions
  , clusterDatabasePool    :: DB.Pool
  , clusterDatabaseRetries :: Int
  , clusterLockMap         :: LockMap
  , clusterStaticConfig    :: HyperionStaticConfig
  }

class HasProgramInfo a where
  toProgramInfo :: a -> ProgramInfo

instance HasProgramInfo ClusterEnv where
  toProgramInfo = clusterProgramInfo

-- | The 'Cluster' monad. It is simply 'Process' with 'ClusterEnv' environment.
type Cluster = ReaderT ClusterEnv Process

-- | 'ClusterEnv' is an instance of 'HasDB' since it contains info that is
-- sufficient to build a 'DB.DatabaseConfig'.
instance DB.HasDB ClusterEnv where
  dbConfigLens = lens get set
    where
      get env = DB.DatabaseConfig
        { dbPool      = env.clusterDatabasePool
        , dbProgramId = programId env.clusterProgramInfo
        , dbRetries   = env.clusterDatabaseRetries
        }
      set h dbConfig = h
        { clusterDatabasePool    = dbConfig.dbPool
        , clusterProgramInfo     = h.clusterProgramInfo { programId = dbConfig.dbProgramId }
        , clusterDatabaseRetries = dbConfig.dbRetries
        }

-- | We make 'ClusterEnv' an instance of 'HasWorkerLauncher'. This makes
-- 'Cluster' an instance of 'HasWorkers' and gives us access to functions in
-- "Hyperion.Remote".
instance HasWorkerLauncher ClusterEnv where
  toWorkerLauncher env =
    env.clusterWorkerLauncher env.clusterJobOptions env.clusterProgramInfo

-- | Type representing resources for an MPI job.
data MPIJob = MPIJob
  { mpiNodes         :: Int
  , mpiNTasksPerNode :: Int
  } deriving (Eq, Ord, Show, Generic, Binary, FromJSON, ToJSON, Typeable)

runCluster :: ClusterEnv -> Cluster a -> IO a
runCluster clusterEnv h =
  runProcessLocalWithRT (hostNameStrategy clusterEnv.clusterStaticConfig)
  rtable (runReaderT h clusterEnv)
  where
    rtable = registerMasterNodeId Nothing
           $ registerLockMap clusterEnv.clusterLockMap initRemoteTable

modifyJobOptions :: (SbatchOptions -> SbatchOptions) -> ClusterEnv -> ClusterEnv
modifyJobOptions f cfg = cfg { clusterJobOptions = f (clusterJobOptions cfg) }

setJobOptions :: SbatchOptions -> ClusterEnv -> ClusterEnv
setJobOptions c = modifyJobOptions (const c)

setJobTime :: NominalDiffTime -> ClusterEnv -> ClusterEnv
setJobTime t = modifyJobOptions $ \opts -> opts { time = t }

setJobMemory :: OsString -> ClusterEnv -> ClusterEnv
setJobMemory m = modifyJobOptions $ \opts -> opts { mem = Just m }

setJobType :: MPIJob -> ClusterEnv -> ClusterEnv
setJobType job = modifyJobOptions $ \opts -> opts
  { nodes = job.mpiNodes
  , nTasksPerNode = job.mpiNTasksPerNode
  }

setSlurmPartition :: OsString -> ClusterEnv -> ClusterEnv
setSlurmPartition p = modifyJobOptions $ \opts -> opts { partition = Just p }

setSlurmConstraint :: OsString -> ClusterEnv -> ClusterEnv
setSlurmConstraint c = modifyJobOptions $ \opts -> opts { constraint = Just c }

setSlurmAccount :: OsString -> ClusterEnv -> ClusterEnv
setSlurmAccount a = modifyJobOptions $ \opts -> opts { account = Just a }

setSlurmQos :: OsString -> ClusterEnv -> ClusterEnv
setSlurmQos a = modifyJobOptions $ \opts -> opts { qos = Just a }

-- | The default number of retries to use in 'withConnectionRetry'. Set to 20.
defaultDBRetries :: Int
defaultDBRetries = 20 -- update haddock if changing the value

dbConfigFromProgramInfo :: ProgramInfo -> IO DB.DatabaseConfig
dbConfigFromProgramInfo pInfo = do
  dbPool <- DB.newDefaultPool (programDatabase pInfo)
  let dbProgramId = programId pInfo
      dbRetries = defaultDBRetries
  return DB.DatabaseConfig{..}

-- | Takes 'HyperionConfig' and returns 'ClusterEnv', the path to the executable,
-- and a new 'ServerState.
--
-- Things to note:
--
--     * 'programId' is generated randomly.
--     * If 'hyperionCommand' is specified in 'HyperionConfig', then
--       'hyperionExec' == 'hyperionCommand'. Otherwise the running executable
--       is copied to 'execDir' with a unique name, and that is used as 'hyperionExec'.
--     * 'newDatabasePath' is used to determine 'programDatabase' from 'initialDatabase'
--       and 'databaseDir', 'programId'.
--     * 'timedProgramDir' is used to determine 'programLogDir' and 'programDataDir'
--       from the values in 'HyperionConfig' and 'programId'.
--     * 'slurmWorkerLauncher' is used for 'clusterWorkerLauncher'
--     * 'clusterDatabaseRetries' is set to 'defaultDBRetries'.
newClusterEnv
  :: HyperionConfig
  -> HyperionStaticConfig
  -> Budget      -- ^ For the Slurm jobs that the program submits
  -> ServerState
  -> Int
  -> IO (ClusterEnv, OsPath)
newClusterEnv HyperionConfig{..} clusterStaticConfig budget serverState holdPort = do
  programId    <- newProgramId
  hyperionExec <- maybe
    (savedExecutable execDir (programIdToOsString programId))
    return
    hyperionCommand
  programDatabase <- newDatabasePath initialDatabase databaseDir programId
  programLogDir <- timedProgramDir logDir programId
  programDataDir <- timedProgramDir dataDir programId
  sbatchTokenPool <- newTokenPool maxSlurmJobs
  let clusterJobOptions = defaultSbatchOptions { Slurm.chdir = Just jobDir }
      clusterProgramInfo = ProgramInfo {..}
      clusterWorkerLauncher = slurmWorkerLauncher emailAddr clusterStaticConfig.workerCommand hyperionExec serverState holdPort sbatchTokenPool budget
      clusterDatabaseRetries = defaultDBRetries
  clusterDatabasePool <- DB.newDefaultPool programDatabase
  clusterLockMap <- newLockMap
  return (ClusterEnv{..}, hyperionExec)

runDBWithProgramInfo :: ProgramInfo -> ReaderT DB.DatabaseConfig IO a -> IO a
runDBWithProgramInfo pInfo m = do
  dbConfigFromProgramInfo pInfo >>= runReaderT m

slurmWorkerLauncher
  :: Maybe OsString      -- ^ Email address to send notifications to if sbatch
                     -- fails or there is an error in a remote
                     -- job. 'Nothing' means no emails will be sent.
  -> ((OsString, [OsString]) -> (OsString, [OsString]))
                     -- ^ Turns 'hyperionWorkerCommand' into the
                     -- command that sbatch runs (the @workerCommand@
                     -- of 'HyperionStaticConfig')
  -> OsPath        -- ^ Path to this hyperion executable
  -> ServerState     -- ^ ServerState used by the Server
  -> Int             -- ^ Port used by the Server (needed for error messages)
  -> TokenPool       -- ^ TokenPool for throttling the number of submitted jobs
  -> Budget          -- ^ The limit on what the submitted jobs may cost
  -> SbatchOptions   -- ^ The job's options. Its name is @jobName@ of the
                     -- options, if given, then the program's id and
                     -- the service's id, joined by @-@.
  -> ProgramInfo
  -> WorkerLauncher JobId
slurmWorkerLauncher emailAddr workerCommand hyperionExec serverState holdPort sbatchTokenPool budget opts progInfo =
  WorkerLauncher {..}
  where
    connectionTimeout = Nothing

    overrideToLogPath = Nothing

    emailAlertUser :: (MonadIO m, Show e) => e -> m ()
    emailAlertUser e = case emailAddr of
      Just toAddr -> emailError (toText toAddr) e
      Nothing     -> return ()

    onRemoteError :: forall b . RemoteError -> Process b -> Process b
    onRemoteError e@(RemoteError sId _) go = do
      let
        errInfo = (e, progInfo, msg)
        msg = mconcat
          [ "This remote process has been put on hold because of an error. "
          , "To retry it, run 'curl localhost:"
          , Text.pack (show holdPort)
          , "/retry/"
          , serviceIdToText sId
          , "'"
          ]
      Log.err errInfo
      emailAlertUser errInfo
      Server.blockUntilRetried serverState sId
      Log.info "Retrying" sId
      go

    withLaunchedWorker :: forall b . Maybe (ServiceId -> OsPath) -> Service -> (JobId -> Process b) -> Process b
    withLaunchedWorker serviceIdToLogPath service goJobId = withToken sbatchTokenPool $
      -- A worker that was used without an error has been told to shut
      -- down, and its job ends by itself. After an error the job may
      -- still be in the queue, or running, and is cancelled. (If this
      -- program ends without getting here, its workers end by
      -- themselves: see 'Hyperion.Worker.runWorker'.)
      bracketOnError (liftIO submit) (liftIO . cancelJob) (goJobId . JobId . jobNumberText)
      where
        -- A failure to cancel is logged and not thrown: the error that
        -- is being handled is the one to report.
        cancelJob :: JobNumber -> IO ()
        cancelJob job = try (scancel job) >>= \case
          Right ()                 -> Log.info "Cancelled job" job
          Left (e :: ScancelError) -> Log.err e
        -- Waits for room in the budget, or throws 'BudgetExhausted',
        -- which is not retried. Then repeatedly run sbatch, with
        -- exponentially increasing time intervals between
        -- failures. Email the user on each failure (see
        -- logSbatchError). We do not allow an SbatchError to
        -- propagate up from here because there is no obvious way to
        -- recover. TODO: maybe use the Server?
        submit =
          submitWithin budget (jobSize opts') $
          retryExponential (try @IO @SbatchError) logSbatchError $
          sbatchCommand opts' cmd args
        progId = programId progInfo
        defaultToLogPath serviceId = programLogDir progInfo </> serviceIdToOsString serviceId <.> "log"
        logFile = fromMaybe defaultToLogPath serviceIdToLogPath service.serviceId
        opts' = opts
          { jobName = Just $ maybe "" (<> "-") opts.jobName
              <> programIdToOsString progId <> "-" <> serviceIdToOsString service.serviceId
          }
        (cmd, args) = workerCommand $ hyperionWorkerCommand hyperionExec service logFile
        logSbatchError e = do
          Log.err e
          emailAlertUser (e, progInfo, service)

    -- Cancelling the service throws in the thread that uses the
    -- worker, and 'withLaunchedWorker' then cancels the job.
    storeCancelAction :: ServiceId -> JobId -> IO () -> Process ()
    storeCancelAction serviceId _ cancelService =
      Server.storeCancelAction serverState serviceId cancelService

    onServiceExit :: ServiceId -> Process ()
    onServiceExit = Server.onServiceExit serverState


-- | Construct a working directory for the given object, using its
-- ObjectId. Will be a subdirectory of 'programDataDir'. Created
-- automatically, and saved in the database.
newWorkDir
  :: ( Binary a
     , Typeable a
     , ToJSON a
     , HasProgramInfo env
     , DB.HasDB env
     , MonadReader env m
     , MonadIO m
     , MonadCatch m
     )
  => a -> m OsPath
newWorkDir = DB.memoizeWithMap (DB.KeyValMap "workDirectories") $ \obj -> do
  dataDir <- asks (programDataDir . toProgramInfo)
  objId <- getObjectId obj
  let workDir = dataDir </> objectIdToOsString objId
  liftIO $ createDirectoryIfMissing True workDir
  return workDir
