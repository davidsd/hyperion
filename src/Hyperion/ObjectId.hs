{-# LANGUAGE DeriveAnyClass     #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings  #-}

module Hyperion.ObjectId where

import Control.Monad.Catch    (MonadCatch)
import Control.Monad.IO.Class (MonadIO)
import Control.Monad.Reader   (MonadReader)
import Data.Aeson             (FromJSON, ToJSON)
import Data.Binary            (Binary)
import Data.Typeable          (Typeable)
import GHC.Generics           (Generic)
import Hyperion.Database      qualified as DB
import Hyperion.OsString      (OsString, hashBase64SafeOsString)

-- | An identifier for an object, useful for building filenames and
-- database entries.
newtype ObjectId = ObjectId OsString
  deriving stock (Eq, Ord, Generic)
  deriving anyclass (Binary, FromJSON, ToJSON)

-- | The name of a directory for the object.
objectDirName :: ObjectId -> OsString
objectDirName (ObjectId i) = "Object_" <> i

-- | The ObjectId of an object is the result of 'hashBase64SafeOsString'. The
-- first time 'getObjectId' is called, it comptues the ObjectId and
-- stores it in the database before returning it. Subsequent calls
-- read the value from the database.
getObjectId
  :: ( Binary a
     , Typeable a
     , ToJSON a
     , DB.HasDB env
     , MonadReader env m
     , MonadIO m
     , MonadCatch m
     )
  => a -> m ObjectId
getObjectId = DB.memoizeWithMap
  (DB.KeyValMap "objectIds")
  (pure . ObjectId . hashBase64SafeOsString)
