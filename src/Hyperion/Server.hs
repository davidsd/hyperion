{-# LANGUAGE DataKinds           #-}
{-# LANGUAGE NoFieldSelectors    #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE TypeFamilies        #-}

-- | The Server allows a user to perform actions in a running Hyperion
-- program via a web api. For example, one can communicate with the
-- server on the command line via curl.

module Hyperion.Server
  ( HyperionServer (..)
  , withHyperionServer
  , ServerState
  , newServerState
  , blockUntilRetried
  , whileCancellable
  , listCancels
  ) where

import Control.Concurrent.MVar     (MVar, newEmptyMVar, readMVar, tryPutMVar)
import Control.Concurrent.STM      (atomically)
import Control.Concurrent.STM.TVar (TVar, modifyTVar, newTVarIO, readTVarIO,
                                    stateTVar)
import Control.Monad               (filterM, when)
import Control.Monad.Catch         (MonadMask, bracket_)
import Control.Monad.IO.Class      (MonadIO, liftIO)
import Data.Map                    (Map)
import Data.Map                    qualified as Map
import Hyperion.Log                qualified as Log
import Hyperion.ServiceId          (ServiceId (..))
import Network.Wai                 ()
import Network.Wai.Handler.Warp    qualified as Warp
import Servant

type HyperionApi =
       "retry"        :> Capture "serviceId" ServiceId :> Get '[JSON] (Maybe ServiceId)
  :<|> "retry-all"    :> Get '[JSON] [ServiceId]
  :<|> "list-retries" :> Get '[JSON] [ServiceId]
  :<|> "cancel"       :> Capture "serviceId" ServiceId :> Get '[JSON] (Maybe ServiceId)
  :<|> "list-cancels" :> Get '[JSON] [ServiceId]

-- | The 'holdMap' contains locks for ServiceId's that were cancelled or
-- died for some other reason. Calling "retry" or "retry-all" releases
-- the associated locks and allows the services to be re-computed.
--
-- The 'cancelMap' contains 'IO ()' actions that can cancel the given
-- ServiceId. In the Cluster monad, calling cancel on a ServiceId will
-- cause it to be eventually added to the holdMap, where one can also
-- "retry" it. In practice, "cancel" basically simulates some kind of
-- failure of the associated job by throwing an AsyncFailed exception
-- in the thread waiting for the job to finish.
data ServerState = MkServerState
  { holdMap   :: TVar (Map ServiceId (MVar ()))
  , cancelMap :: TVar (Map ServiceId (IO ()))
  }

newServerState :: IO ServerState
newServerState =
  MkServerState
  <$> newTVarIO Map.empty
  <*> newTVarIO Map.empty

server :: ServerState -> Server HyperionApi
server state =
  (\serviceId -> onlyIf serviceId <$> retryService state serviceId)
  :<|> retryAll state
  :<|> listRetries state
  :<|> (\serviceId -> onlyIf serviceId <$> cancelService state serviceId)
  :<|> listCancels state
  where
    onlyIf serviceId wasThere = if wasThere then Just serviceId else Nothing

listRetries :: MonadIO m => ServerState -> m [ServiceId]
listRetries state =
  liftIO $ fmap Map.keys (readTVarIO state.holdMap)

retryAll :: MonadIO m => ServerState -> m [ServiceId]
retryAll state = do
  services <- listRetries state
  filterM (retryService state) services

-- | Releases the hold of the given service. The result says whether there was one.
retryService :: MonadIO m => ServerState -> ServiceId -> m Bool
retryService state serviceId = liftIO $ do
  serviceMap <- readTVarIO state.holdMap
  case Map.lookup serviceId serviceMap of
    Just holdVar -> do
      unblocked <- tryPutMVar holdVar ()
      when (not unblocked) $ Log.warn "Service already unblocked" serviceId
      atomically $ modifyTVar state.holdMap (Map.delete serviceId)
      return True
    Nothing -> return False

-- | Start a hold associated to the given service. Returns an IO action
-- that blocks until the hold is released
blockUntilRetried :: MonadIO m => ServerState -> ServiceId -> m ()
blockUntilRetried state serviceId = liftIO $ do
  holdVar <- newEmptyMVar
  -- This will loose the blocking MVar if serviceId is already blocked
  atomically $ modifyTVar state.holdMap (Map.insert serviceId holdVar)
  readMVar holdVar

-- | Lookup the given serviceId in the cancelMap and run the
-- associated action if it exists. We also remove the action from the
-- cancelMap so that it cannot be run twice (which would result in an
-- error). The result says whether there was one.
cancelService :: MonadIO m => ServerState -> ServiceId -> m Bool
cancelService state serviceId = liftIO $ do
  maybeCancelAction <- atomically $
    stateTVar state.cancelMap $ \m ->
    (Map.lookup serviceId m, Map.delete serviceId m)
  case maybeCancelAction of
    Just action -> do
      action
      pure True
    Nothing -> pure False

-- | List all the ServiceId's that can be cancelled
listCancels :: MonadIO m => ServerState -> m [ServiceId]
listCancels state =
  liftIO $ fmap Map.keys (readTVarIO state.cancelMap)

-- | Runs the given action for the service. Meanwhile the server's "cancel" for the service
-- runs the given 'IO' action, which is to stop it.
whileCancellable :: (MonadIO m, MonadMask m) => ServerState -> ServiceId -> IO () -> m a -> m a
whileCancellable state serviceId cancelAction =
  bracket_ (storeCancelAction state serviceId cancelAction) (deleteCancelAction state serviceId)

-- | Store the given action in the cancelMap
storeCancelAction :: MonadIO m => ServerState -> ServiceId -> IO () -> m ()
storeCancelAction state serviceId cancelAction = liftIO $
  atomically $ modifyTVar state.cancelMap (Map.insert serviceId cancelAction)

-- | Remove the associated action from the cancelMap
deleteCancelAction :: MonadIO m => ServerState -> ServiceId -> m ()
deleteCancelAction state serviceId = liftIO $
  atomically $ modifyTVar state.cancelMap (Map.delete serviceId)

-- | A running server.
data HyperionServer = MkHyperionServer
  { state :: ServerState
  , port  :: Int
  }

-- | Start the hold server on an available port and pass it to the
-- given action. The server is killed after the action finishes.
withHyperionServer :: (HyperionServer -> IO a) -> IO a
withHyperionServer go = do
  state <- newServerState
  Warp.withApplication (pure (serve (Proxy @HyperionApi) (server state))) $ \port ->
    go MkHyperionServer { state = state, port = port }
