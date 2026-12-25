{-# LANGUAGE DeriveAnyClass      #-}
{-# LANGUAGE DerivingStrategies  #-}
{-# LANGUAGE LambdaCase          #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE StaticPointers      #-}

module Hyperion.Worker
  ( WorkerLauncher(..)
  , RemoteError(..)
  , WorkerConnectionTimeout
  , RemoteProcessRunner
  , Service(..)
  , emptyStoreCancelAction
  , emptyOnServiceExit
  , encodeService
  , decodeService
  , serviceNodeId
  , withWorker
  , withRemoteRunProcess
  , mkSerializableClosureProcess
  , runWorker
  , WorkerEnd(..)
  , getMasterNodeId
  , registerMasterNodeId
  , getWorkerStaticConfig
  , initWorkerRemoteTable
  ) where

import Control.Concurrent                  (myThreadId)
import Control.Concurrent.MVar             (MVar, isEmptyMVar, newEmptyMVar,
                                            putMVar, readMVar)
import Control.Distributed.Process         hiding (bracket, catch, try)
import Control.Distributed.Process.Async   (AsyncResult (..), async, task, wait)
import Control.Distributed.Process.Closure (SerializableDict (..))
import Control.Distributed.Process.Node    qualified as Node
import Control.Distributed.Static          (registerStatic, staticLabel)
import Control.Exception                   (IOException, throwTo)
import Control.Monad                       (forM_)
import Control.Monad.Catch                 (Exception, bracket, catch, throwM,
                                            tryJust)
import Control.Monad.Extra                 (whenM)
import Control.Monad.Trans.Maybe           (MaybeT (..))
import Data.Binary                         (Binary)
import Data.Constraint                     (Dict (..))
import Data.Data                           (Typeable)
import Data.Foldable                       (asum)
import Data.Maybe                          (mapMaybe)
import Data.Rank1Dynamic                   (toDynamic)
import Data.Time.Clock                     (NominalDiffTime)
import GHC.Generics                        (Generic)
import Hyperion.CallClosure                (call')
import Hyperion.Config                     (HyperionStaticConfig)
import Hyperion.Log                        qualified as Log
import Hyperion.OsPath                     (OsPath, OsString)
import Hyperion.ServiceId                  (ServiceId (..), newServiceId)
import Hyperion.Static                     (Serializable, ptrAp)
import Hyperion.Util                       (decodeBinaryFromBase64,
                                            encodeBinaryToBase64,
                                            nominalDiffTimeToMicroseconds,
                                            tryLogException)
import System.Directory                    (listDirectory)
import System.Posix.IO                     (FdOption (CloseOnExec), setFdOption,
                                            stdError)
import Text.Read                           (readMaybe)

-- | Why a worker ended.
data WorkerEnd
  = -- | Its master had no more use for it.
    ToldToShutDown
    -- | Its master's node was gone, with what the worker was told of
    -- it. What the worker was computing is abandoned.
  | MasterGone DiedReason
  deriving stock (Eq, Show)

data RemoteError = RemoteError ServiceId RemoteErrorType
  deriving (Show, Exception)

-- | Detailed type for 'RemoteError'. The constructors correspond to various
-- possible 'AsyncResult's.
data RemoteErrorType
  = RemoteAsyncFailed DiedReason
  | RemoteAsyncLinkFailed DiedReason
  | RemoteAsyncCancelled
  | RemoteAsyncPending
  | RemoteException String
  deriving (Show)

data WorkerConnectionTimeout = WorkerConnectionTimeout ServiceId
  deriving (Show, Exception)

-- | 'WorkerLauncher' type parametrized by a type for job id.
data WorkerLauncher j = WorkerLauncher
  { -- | A function that launches a worker for the given 'Service' and
    -- supplies its job id to the given continuation. The first
    -- argument is a custom serviceIdToLogPath function (in practice
    -- it's overrideToLogPath).
    withLaunchedWorker :: forall b . Maybe (ServiceId -> OsPath) -> Service -> (j -> Process b) -> Process b
  -- | An optional function to override log path for a worker.
  , overrideToLogPath  :: Maybe (ServiceId -> OsPath)
    -- | Timeout for the worker to connect. If the worker is launched
    -- into a Slurm queue, it may take a very long time to connect. In
    -- that case, it is recommended to set 'connectionTimeout' =
    -- 'Nothing'. It does not limit how long the worker is used.
  , connectionTimeout  :: Maybe NominalDiffTime
    -- | A handler for 'RemoteError's.  'onRemoteError' can do things
    -- like blocking before rerunning the remote process, or simply
    -- rethrowing the error.
  , onRemoteError      :: forall b . RemoteError -> Process b -> Process b
    -- | Store an action that cancels the current worker by raising a
    -- RemoteError in its thread. The stored action could be called by
    -- some external process if there is a problem.
  , storeCancelAction  :: ServiceId -> j -> IO () -> Process ()
    -- | A hook to run an action when the given Service is finished.
  , onServiceExit      :: ServiceId -> Process ()
    -- | The level at which the log says that a worker is started, has
    -- connected and is no longer used: 'Log.Info' if a worker is a Slurm
    -- job, 'Log.Debug' if there can be thousands of them in one job.
  , launchLogLevel     :: Log.Level
  }

-- | Type for basic master to worker messaging
data WorkerControlMessage = Connected | ShutDown
  deriving (Read, Show, Generic, Binary)

-- | Something on the master that a worker can connect to in order to
-- get instructions
data Service = MkService
  { serviceId      :: ServiceId
  , workerInfoPort :: SendPort WorkerInfo
  }
  deriving (Eq, Show, Generic, Binary)

-- | Info about a worker that a master needs to run computations on it
-- and shut it down.
data WorkerInfo = MkWorkerInfo
  { workerNodeId          :: NodeId
  , workerControlSendPort :: SendPort WorkerControlMessage
  }
  deriving (Show, Generic, Binary)

-- | Encode a 'Service' to url-safe base64 encoded binary. Used for
-- passing the 'Service' on the command line.
encodeService :: Service -> OsString
encodeService = encodeBinaryToBase64

-- | Decode a 'Service' from url-safe base64 encoded binary. Used for
-- parsing from a command line argument. This function should be the
-- inverse of 'encodeService':
--
-- Right s == decodeService (encodeService s)
--
decodeService :: OsString -> Either String Service
decodeService = decodeBinaryFromBase64

-- | The 'NodeId' of the master associated with the given 'Service'
serviceNodeId :: Service -> NodeId
serviceNodeId = processNodeId . sendPortProcessId . sendPortId . workerInfoPort

-- | Ignore the given cancel action.
emptyStoreCancelAction :: ServiceId -> j -> IO () -> Process ()
emptyStoreCancelAction _ _ _ = pure ()

-- | Do nothing when the 'Service' is finished.
emptyOnServiceExit :: ServiceId -> Process ()
emptyOnServiceExit _ = pure ()

-- | The main worker process.
--
-- Repeatedly (at most 5 times) send our own 'WorkerInfo' to a master
-- node until it replies 'Connected' (timeout 10 seconds for each
-- attempt).  Then wait for a 'ShutDown' signal, or for the master's
-- node to be gone: the master has ended without a 'ShutDown', or the
-- connection to it is lost, and then nothing can reach this worker
-- any more. In both cases the worker ends, and with it whatever it is
-- running; the result says which it was.
--
-- While waiting, other processes will be run in a different thread,
-- invoked by master through our 'NodeId'.
runWorker :: Service -> Process WorkerEnd
runWorker service = do
  selfNodeId <- getSelfNode
  (controlSendPort, controlReceivePort) <- newChan
  let
    myWorkerInfo = MkWorkerInfo selfNodeId controlSendPort
    connectToMaster = do
      Log.debug "Connecting to master" service
      sendChan service.workerInfoPort myWorkerInfo
      receiveChanTimeout (10*1000*1000) controlReceivePort

  runMaybeT (asum (replicate 5 (MaybeT connectToMaster))) >>= \case
    Just Connected -> do
      Log.textAt Log.Debug "Successfully connected to master."
      liftIO hideOpenFilesFromPrograms
      _ :: MonitorRef <- monitorNode (serviceNodeId service)
      receiveWait
        [ matchChan controlReceivePort $ \case
            Connected -> Log.throwError "Unexpected 'Connected' received."
            ShutDown  -> Log.textAt Log.Debug "Shutting down." >> pure ToldToShutDown
        , match $ \(NodeMonitorNotification _ _ reason) -> do
            Log.warn "The master is gone. Shutting down" reason
            pure (MasterGone reason)
        ]
    _ -> Log.valueAt Log.Error "Couldn't connect to the master of" service >> die ()

-- | Programs that this process starts from now on do not inherit the
-- files and connections it has open, other than standard input, output
-- and error.
--
-- The connection that this worker opened to its master would otherwise
-- stay open for as long as a program it started runs, also when the
-- worker itself is dead, and the master would not learn of the death
-- until then. Connections opened later are not covered: call this once
-- the worker is connected.
hideOpenFilesFromPrograms :: IO ()
hideOpenFilesFromPrograms = do
  descriptors <- mapMaybe readMaybe <$> listDirectory "/dev/fd"
  forM_ (filter (> stdError) descriptors) $ \descriptor ->
    setFdOption descriptor CloseOnExec True
      -- It has been closed since it was listed, as the one that read
      -- the list has.
      `catch` \(_ :: IOException) -> pure ()

-- | receiveChan with an optional timeout
receiveChanMaybeTimeout
  :: (Binary a, Typeable a)
  => Maybe NominalDiffTime
  -> ReceivePort a
  -> Process (Maybe a)
receiveChanMaybeTimeout (Just t) = receiveChanTimeout (nominalDiffTimeToMicroseconds t)
receiveChanMaybeTimeout Nothing  = fmap Just . receiveChan

-- | Start a new remote worker using 'WorkerLauncher' and call a
-- continuation with the 'NodeId' and 'ServiceId' of that worker.
--
-- Throws ('throwM') a 'WorkerConnectionTimeout' if worker times out
-- (timeout described in 'WorkerLauncher')
--
-- The call to the user function is 'bracket'ed by worker startup and
-- shutdown procedures.
withWorker
  :: Show j
  => WorkerLauncher j
  -> (NodeId -> ServiceId -> Process a)
  -> Process a
withWorker launcher go = do
  serviceId <- newServiceId
  withWorkerOfId launcher serviceId $ \nodeId -> go nodeId serviceId

-- | 'withWorker' with the given 'ServiceId', which no worker may have had before.
withWorkerOfId
  :: Show j
  => WorkerLauncher j
  -> ServiceId
  -> (NodeId -> Process a)
  -> Process a
withWorkerOfId launcher serviceId go = do
  (workerInfoSendPort, workerInfoRecievePort) <- newChan
  let myService = MkService serviceId workerInfoSendPort
  -- Start a remote worker with instructions to contact this 'Service'
  withLaunchedWorker launcher launcher.overrideToLogPath myService $ \jobId -> do
    Log.valueAt launcher.launchLogLevel "Deployed worker" (serviceId, jobId)
    myThread <- liftIO myThreadId
    let cancelMe = throwTo myThread (RemoteError serviceId RemoteAsyncCancelled)
    launcher.storeCancelAction serviceId jobId cancelMe
    let
      -- Wait for the worker to connect and send its 'WorkerInfo'
      acquireWorker = do
        connectionResult <- receiveChanMaybeTimeout launcher.connectionTimeout workerInfoRecievePort
        case connectionResult of
          Nothing -> Log.throw (WorkerConnectionTimeout serviceId)
          Just workerInfo -> do
            Log.valueAt launcher.launchLogLevel "Acquired worker" (serviceId, jobId, workerInfo.workerNodeId)
            -- Confirm that the worker connected successfully
            sendChan workerInfo.workerControlSendPort Connected
            return workerInfo
      -- Send the 'ShutDown' message to the worker
      releaseWorker workerInfo = do
        Log.valueAt launcher.launchLogLevel "Worker finished" (serviceId, jobId)
        launcher.onServiceExit serviceId
        sendChan workerInfo.workerControlSendPort ShutDown
      useWorker workerInfo = go workerInfo.workerNodeId
    bracket acquireWorker releaseWorker useWorker

-- * Functions related to running remote functions

-- | A process that generates the 'Closure' to be run on a remote machine.
data SerializableClosureProcess a = SerializableClosureProcess
  { -- | Process to generate a closure. This process will be run when
    -- a remote location has been identified that the closure can be
    -- sent to.
    runClosureProcess :: Process (Closure (Process (Either String a)))
    -- | Dict for seralizing the result.
  , staticSDict       :: Closure (SerializableDict (Either String a))
    -- | The result of 'runClosureProcess', once it has run. It is not run again if
    -- this value is used again, as it is when 'Hyperion.HasWorkers.remoteEvalM' runs
    -- a computation again after an error. ('Hyperion.Job.remoteEvalJobM' makes a new
    -- value for each try.)
  , closureVar        :: MVar (Closure (Process (Either String a)))
  }

-- | Get closure and memoize the result
getClosure :: SerializableClosureProcess a -> Process (Closure (Process (Either String a)))
getClosure s = do
  whenM (liftIO (isEmptyMVar s.closureVar)) $ do
    c <- s.runClosureProcess
    liftIO $ putMVar s.closureVar c
  liftIO $ readMVar s.closureVar

-- | The type of a function that takes a 'SerializableClosureProcess'
-- and runs the 'Closure' on a remote machine. In case the remote
-- machine returns a 'Left' value (i.e. an error), throws this value
-- wrapped in 'RemoteError' of type 'RemoteException'. May throw other
-- 'RemoteError's if remote execution fails in any way.
type RemoteProcessRunner =
  forall a . (Binary a, Typeable a) => SerializableClosureProcess a -> Process a

-- | Starts a new remote worker and runs a user function, which is
-- supplied with 'RemoteProcessRunner' for running closures on that
-- worker. If a 'RemoteError' of that worker occurs, it is handled by the
-- 'onRemoteError' supplied in the 'WorkerLauncher'. One of another
-- worker, which the user function may use too, is not handled here.
withRemoteRunProcess
  :: Show j
  => WorkerLauncher j
  -> (RemoteProcessRunner -> Process a)
  -> Process a
withRemoteRunProcess launcher go = do
  serviceId <- newServiceId
  let ownError e@(RemoteError failed _) = if failed == serviceId then Just e else Nothing
  -- Not 'catch': its handler runs with asynchronous exceptions masked, and so would
  -- everything that is run again.
  tryJust ownError (goWithRemote serviceId) >>= \case
    Right result -> pure result
    Left e       -> onRemoteError launcher e (withRemoteRunProcess launcher go)
  where
    goWithRemote serviceId =
      withWorkerOfId launcher serviceId $ \workerNodeId ->
      go $ \serailizableClosureProcess -> do
      c <- getClosure serailizableClosureProcess
      a <- wait =<< async (task $ call' serailizableClosureProcess.staticSDict workerNodeId c)
      case a of
        AsyncDone (Right result) -> pure result
        -- By throwing an exception out of withWorker, we ensure that
        -- the offending worker will be sent the ShutDown signal,
        -- since withWorker uses 'bracket'
        AsyncDone (Left err)     -> throwM $ RemoteError serviceId $ RemoteException err
        AsyncFailed reason       -> throwM $ RemoteError serviceId $ RemoteAsyncFailed reason
        AsyncLinkFailed reason   -> throwM $ RemoteError serviceId $ RemoteAsyncLinkFailed reason
        AsyncCancelled           -> throwM $ RemoteError serviceId $ RemoteAsyncCancelled
        AsyncPending             -> throwM $ RemoteError serviceId $ RemoteAsyncPending

-- | Construct a SerializableClosureProcess for evaluating the closure
-- 'mb' on a remote machine. The action 'mb' that produces the
-- 'Closure' will only be run once -- when a worker first becomes
-- available. The MVar 'v' caches the resulting Closure (so it can be
-- re-used in the event of an error and retry), which will then be
-- sent across the network.
--
-- Note that we wrap the given closure in tryLogException. Thus,
-- exception handling is added by catching any exception @e@, logging
-- @e@ with 'Log.err' (on the worker), and returning a 'Left' result
-- with the textual representation of @e@ from 'Show' instance.
mkSerializableClosureProcess
  :: Typeable b
  => Closure (Dict (Serializable b))
  -> Process (Closure (Process b))
  -> Process (SerializableClosureProcess b)
mkSerializableClosureProcess bDict mb = do
  v <- liftIO newEmptyMVar
  pure $ SerializableClosureProcess
    { runClosureProcess = fmap (static tryLogException `ptrAp`) mb
    , staticSDict       = static (\Dict -> SerializableDict) `ptrAp` bDict
    , closureVar        = v
    }

-- * Initializing the 'RemoteTable' for a worker.

-- | Each worker needs to have access to the master 'NodeId' and
-- 'HyperionStaticConfig'. We make this information available by the
-- RemoteTable for the worker, which is a mapping from 'String' labels
-- to data available in the 'Process' monad. An alternative would be
-- for the master to send this data each time it spawns a process on a
-- 'Worker'. Note that 'getMasterNodeId' and 'getWorkerStaticConfig'
-- will fail if called in a 'Process' that was not started with
-- 'initWorkerRemoteTable'.

masterNodeIdLabel :: String
masterNodeIdLabel = "masterNodeIdLabel"

masterNodeIdStatic :: Static (Maybe NodeId)
masterNodeIdStatic = staticLabel masterNodeIdLabel

getMasterNodeId :: Process (Maybe NodeId)
getMasterNodeId = unStatic masterNodeIdStatic

registerMasterNodeId :: Maybe NodeId -> RemoteTable -> RemoteTable
registerMasterNodeId nid = registerStatic masterNodeIdLabel (toDynamic nid)

workerStaticConfigLabel :: String
workerStaticConfigLabel  = "workerStaticConfig"

workerStaticConfigStatic :: Static HyperionStaticConfig
workerStaticConfigStatic = staticLabel workerStaticConfigLabel

getWorkerStaticConfig :: Process HyperionStaticConfig
getWorkerStaticConfig = unStatic workerStaticConfigStatic

registerWorkerStaticConfig :: HyperionStaticConfig -> RemoteTable -> RemoteTable
registerWorkerStaticConfig staticConfig =
  registerStatic workerStaticConfigLabel (toDynamic staticConfig)

initWorkerRemoteTable :: HyperionStaticConfig -> Maybe NodeId -> RemoteTable
initWorkerRemoteTable staticConfig nid =
  registerWorkerStaticConfig staticConfig .
  registerMasterNodeId nid $
  Node.initRemoteTable
