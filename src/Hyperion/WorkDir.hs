{-# LANGUAGE DeriveAnyClass             #-}
{-# LANGUAGE DerivingStrategies         #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE NoFieldSelectors           #-}
{-# LANGUAGE OverloadedRecordDot        #-}
{-# LANGUAGE OverloadedStrings          #-}
{-# LANGUAGE StaticPointers             #-}

-- | Work directories: one for each computation, which only that computation may use
-- while it runs.
module Hyperion.WorkDir
  ( WorkDir (..)
  , withWorkDir
  , WorkDirInUse (..)
  , withClaimedDir
  ) where

import Control.Exception       (IOException, finally, onException, throwIO, try,
                                tryJust)
import Control.Monad           (guard, unless)
import Control.Monad.Catch     (Exception, MonadMask, bracket)
import Control.Monad.IO.Class  (MonadIO, liftIO)
import Control.Monad.Reader    (MonadReader, asks)
import Data.Aeson              (ToJSON)
import Data.Binary             (Binary)
import Data.Text               (Text)
import Data.Text               qualified as Text
import Data.Text.IO            qualified as Text
import Data.Typeable           (Typeable)
import GHC.IO.Handle.Lock      (LockMode (..), hTryLock, hUnlock)
import Hyperion.Cluster        (HasProgramInfo (..), ProgramInfo (..))
import Hyperion.Database       qualified as DB
import Hyperion.ObjectId       (getObjectId, objectIdToOsString)
import Hyperion.OsPath         (OsPath, (</>))
import Hyperion.OsString       (toString, toText)
import Hyperion.ProgramId      (programIdToOsString)
import Hyperion.Static         (Dict (..), Static (..))
import Network.BSD             (getHostName)
import System.Directory.OsPath (createDirectoryIfMissing)
import System.IO               (Handle, hClose, hFlush, hSetFileSize)
import System.IO.Error         (isAlreadyInUseError)
import System.Posix.IO         (OpenFileFlags (..), OpenMode (..), closeFd,
                                defaultFileFlags, fdToHandle, openFd)
import System.Posix.Process    (getProcessID)

-- | The directory where a computation keeps its files. It is the same each time the
-- computation runs, so it also names the computation. 'withWorkDir' makes one, and claims
-- it.
newtype WorkDir = MkWorkDir { path :: OsPath }
  deriving stock (Eq, Ord, Show)
  deriving newtype (Binary)

instance Static (Binary WorkDir) where closureDict = static Dict

-- | Run a computation with the work directory of the given object, which no other
-- computation can use until it ends (see 'withClaimedDir'). Throws 'WorkDirInUse' at
-- once if another one is using it: a thread of this program with the same object, or
-- another program that was started from the same database.
--
-- The claim is this program's, not its jobs'. If the program dies with its node, a job
-- can go on for a while and still write in the directory. Then check with @squeue@
-- that its jobs are gone before starting from its database.
--
-- The directory is a subdirectory of 'programDataDir', named by the object's
-- ObjectId. It is created if needed and saved in the database, so that a program
-- started from this one's database goes on in the same directory.
withWorkDir
  :: ( Binary a
     , Typeable a
     , ToJSON a
     , HasProgramInfo env
     , DB.HasDB env
     , MonadReader env m
     , MonadIO m
     , MonadMask m
     )
  => a -> (WorkDir -> m r) -> m r
withWorkDir object go = do
  programInfo <- asks toProgramInfo
  dir <- DB.memoizeWithMap (DB.KeyValMap "workDirectories") (newWorkDir programInfo) object
  self <- liftIO $ do
    -- Also if it is in the database: it may have been deleted since.
    createDirectoryIfMissing True dir
    host <- getHostName
    pid  <- getProcessID
    pure $ mconcat
      [ "program ", toText (programIdToOsString programInfo.programId)
      , ", process ", Text.pack (show pid), " on ", Text.pack host
      ]
  withClaimedDir self dir (go (MkWorkDir dir))
  where
    newWorkDir programInfo obj = do
      objId <- getObjectId obj
      pure (programInfo.programDataDir </> objectIdToOsString objId)

-- | Another computation is using the directory.
data WorkDirInUse = MkWorkDirInUse
  { dir    :: OsPath
    -- | Who is using it, as given to 'withClaimedDir'. If several threads and programs
    -- try at the same moment, it may be the wrong one of them.
  , usedBy :: Text
  }
  deriving stock (Eq, Show)
  deriving anyclass Exception

-- | Run the action while no one else can claim the directory, which has to
-- exist: not another program, on this node or another, and not another thread of
-- this one. Throws 'WorkDirInUse' at once if someone has claimed it. The text says
-- who we are, for the error that others get.
--
-- The claim is a lock on a file in the directory. The operating system gives the
-- lock up when the program ends, however it ends, so a claim never has to be
-- cleaned up. The file stays, and means nothing without the lock.
--
-- This keeps out only those who claim the directory too. Reading or writing files
-- in it is possible without.
withClaimedDir :: (MonadIO m, MonadMask m) => Text -> OsPath -> m a -> m a
withClaimedDir self dir = bracket (liftIO claim) (liftIO . giveUp) . const
  where
    -- Closing the file would not always be enough. A program that another thread is just
    -- starting has a copy of the open file for a moment, and the lock lasts until the last
    -- copy is closed.
    giveUp handle = hUnlock handle `finally` hClose handle

    claimFile = toString (dir </> "claim")

    claim = do
      -- Programs that we start do not inherit the file. They would keep the lock
      -- after our end.
      fd <- openFd claimFile ReadWrite defaultFileFlags { creat = Just 0o644, cloexec = True }
      -- Haskell's runtime lets a program open a file for writing only once. So
      -- if it is open already, another thread has the claim.
      opened <- tryJust (guard . isAlreadyInUseError) (fdToHandle fd) `onException` closeFd fd
      case opened of
        Left ()      -> closeFd fd >> throwIO (MkWorkDirInUse dir (self <> " (this program)"))
        Right handle -> lockAndSign handle `onException` hClose handle

    lockAndSign :: Handle -> IO Handle
    lockAndSign handle = do
      locked <- hTryLock handle ExclusiveLock
      unless locked $ do
        hClose handle
        other <- try (Text.readFile claimFile)
        throwIO $ MkWorkDirInUse dir $ case other of
          Right text | not (Text.null text) -> Text.strip text
          Right _                           -> "unknown"
          Left e                            -> "unknown: " <> Text.pack (show (e :: IOException))
      hSetFileSize handle 0
      Text.hPutStrLn handle self
      hFlush handle
      pure handle
