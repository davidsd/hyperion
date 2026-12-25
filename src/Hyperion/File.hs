{-# LANGUAGE OverloadedStrings #-}

-- | Copying, moving and removing single files.
module Hyperion.File
  ( safeCopyFile
  , safeMoveFile
  , removeFileIfExists
  ) where

import Control.Exception       (throwIO, tryJust)
import Control.Monad           (guard, void)
import GHC.IO.Exception        (IOErrorType (UnsupportedOperation))
import Hyperion.Log            qualified as Log
import Hyperion.OsPath         (OsPath, OsString, takeDirectory, (<.>))
import System.Directory.OsPath (copyFile, createDirectoryIfMissing, removeFile,
                                renameFile)
import System.IO.Error         (catchIOError, ioeGetErrorType,
                                isDoesNotExistError)

-- | Copies a file so that nobody sees a half-written one at the destination, whose
-- directory is created if needed: the copy is made beside it under another name, and then
-- renamed. The two files can be on different file systems. On the same one a file that is
-- no longer needed at its old place is better renamed.
--
-- The first argument makes the other name unique among those who write the same file at
-- the same time.
safeCopyFile :: OsString -> OsPath -> OsPath -> IO ()
safeCopyFile uniqueString fromFile toFile = do
  let temporaryFile = toFile <.> uniqueString <.> "copy"
  createDirectoryIfMissing True $ takeDirectory toFile
  copyFile fromFile temporaryFile
  renameFile temporaryFile toFile

-- | Moves a file, to a directory that is created if needed. If the destination is on
-- another file system, the file is copied with 'safeCopyFile' and then removed.
safeMoveFile :: OsString -> OsPath -> OsPath -> IO ()
safeMoveFile uniqueString fromFile toFile = do
  Log.debug "Moving file" (fromFile, toFile)
  createDirectoryIfMissing True $ takeDirectory toFile
  renameFile fromFile toFile
    -- Between file systems renameFile fails with "unsupported operation (Invalid
    -- cross-device link)". Any other error, such as a full disk or a missing permission,
    -- would come again with a copy.
    `catchIOError` \e -> case ioeGetErrorType e of
      UnsupportedOperation -> do
        safeCopyFile uniqueString fromFile toFile
        removeFile fromFile
      _ -> throwIO e

-- | Removes a file. It is no error if there is none.
removeFileIfExists :: OsPath -> IO ()
removeFileIfExists = void . tryJust (guard . isDoesNotExistError) . removeFile
