{-# LANGUAGE LambdaCase        #-}
{-# LANGUAGE OverloadedStrings #-}
-- So that each of the global variables is one 'IORef', whatever the optimizer does.
{-# OPTIONS_GHC -fno-cse #-}

-- | Logging, callable from anywhere in 'IO', and throwing errors that are
-- logged first.
--
-- The log is this process's 'stderr', or the file that 'redirectToFile' puts in
-- its place, where the output of the programs it runs goes too. An entry is one
-- line: the time, a level (@DEBUG@, @INFO@, @WARN@ or @ERROR@) and a message, for
-- example
--
-- > 2026-12-22T22:32:34.123-08:00 INFO Host: "exp-1-23"
-- > 2026-12-22T22:33:15.310-08:00 INFO Ran {"program":"/opt/bin/sdpb","exitCode":0,"seconds":41.2}
--
-- The second form is for entries that programs read; see 'event'.
--
-- Entries below the threshold are left out: by default those at 'Debug', which is
-- for what happens many times in a normal run, such as each request to a service or
-- each start of a short-lived worker. The option @--debug-log@ of a hyperion program
-- keeps them, in the master and in every worker.
--
-- An entry is written whole, in one piece, before the function that logs it
-- returns. So entries from different threads do not mix, and none is lost when
-- the process is killed.
module Hyperion.Log
  ( -- * Logging
    text
  , info
  , debug
  , warn
  , err
  , event
  , flush
    -- * Levels
  , Level (..)
  , textAt
  , textTo
  , valueAt
  , eventAt
  , setThreshold
  , getThreshold
    -- * Logging an error and throwing it
  , throw
  , throwError
    -- * Where the log goes
  , redirectToFile
  , getLogFile
    -- * Values as text
  , about
  , showText
  , prettyShowText
  ) where

import Control.Exception       (evaluate)
import Control.Monad           (forM_, when)
import Control.Monad.Catch     (Exception, MonadThrow, throwM)
import Control.Monad.IO.Class  (MonadIO, liftIO)
import Data.Aeson.Encoding     (Series, encodingToLazyByteString, pairs)
import Data.ByteString         qualified as ByteString
import Data.ByteString.Lazy    (toStrict)
import Data.IORef              (IORef, newIORef, readIORef, writeIORef)
import Data.Text               (Text)
import Data.Text               qualified as Text
import Data.Text.Encoding      (decodeUtf8, encodeUtf8)
import Data.Time.Format        (defaultTimeLocale, formatTime)
import Data.Time.LocalTime     (getZonedTime)
import GHC.IO.Handle           (hDuplicateTo)
import Hyperion.OsPath         (OsPath, takeDirectory)
import System.Directory.OsPath (createDirectoryIfMissing)
import System.File.OsPath      (openFile)
import System.IO               (BufferMode (..), Handle, IOMode (..),
                                hFlush, hSetBuffering, stderr, stdout)
import System.IO.Unsafe        (unsafePerformIO)
import Text.Show.Pretty        (ppShow)

-- | How serious an entry is.
data Level = Debug | Info | Warn | Error
  deriving (Eq, Ord, Show)

levelWord :: Level -> Text
levelWord = \case
  Debug -> "DEBUG"
  Info  -> "INFO"
  Warn  -> "WARN"
  Error -> "ERROR"

-- | Log a message at a level, unless that is below the threshold. The message is
-- then not computed.
textAt :: MonadIO m => Level -> Text -> m ()
textAt = textTo stderr

-- | 'textAt' for a log of its own, such as that of one group of programs. The entry
-- is kept on one line: a line break inside the message is written as @\\n@, as 'show'
-- does, and one at its end is dropped.
--
-- The entry is handed over in one piece, under the handle's lock, and flushed, so it
-- does not wait in the process whatever the handle's buffering is.
textTo :: MonadIO m => Handle -> Level -> Text -> m ()
textTo handle level message = liftIO $ do
  threshold <- getThreshold
  when (level >= threshold) $ do
    -- Before the time is taken, since the message can take long to compute.
    line <- evaluate (oneLine message)
    now <- getTimestamp
    ByteString.hPut handle $ encodeUtf8 $
      Text.unwords [now, levelWord level, line] <> "\n"
    hFlush handle
  where
    oneLine = Text.replace "\r" "\\r" . Text.replace "\n" "\\n" . Text.dropWhileEnd (== '\n')

-- | A message about a value: @message: value@.
about :: Show a => Text -> a -> Text
about message a = message <> ": " <> showText a

-- | Log a message.
text :: MonadIO m => Text -> m ()
text = textAt Info

-- | Log a message about a value, which is written with 'show'.
info :: (Show a, MonadIO m) => Text -> a -> m ()
info = valueAt Info

-- | 'info' at any level.
valueAt :: (Show a, MonadIO m) => Level -> Text -> a -> m ()
valueAt level message a = textAt level (about message a)

-- | 'info' for what is only of use when looking for a fault.
debug :: (Show a, MonadIO m) => Text -> a -> m ()
debug = valueAt Debug

-- | 'info' for something that may be wrong but does not stop the computation.
warn :: (Show a, MonadIO m) => Text -> a -> m ()
warn = valueAt Warn

-- | Log an error.
err :: (Show a, MonadIO m) => a -> m ()
err e = textAt Error (showText e)

-- | Log that something happened, with named fields that programs can read: the
-- message, a space and a JSON object with the fields in the order given.
--
-- > Log.event "Ran" ["program" .= program, "seconds" .= seconds]
--
-- Programs that read logs rely on the message and the names of the fields. A name
-- says the unit, where there is one.
event :: MonadIO m => Text -> [Series] -> m ()
event = eventAt Info

-- | 'event' at any level.
eventAt :: MonadIO m => Level -> Text -> [Series] -> m ()
eventAt level message fields = textAt level $
  message <> " " <> decodeUtf8 (toStrict (encodingToLazyByteString (pairs (mconcat fields))))

-- | Same as 'throwM' but first logs the error using 'err'.
throw :: (MonadThrow m, MonadIO m, Exception e) => e -> m a
throw e = do
  err e
  throwM e

-- | Same as 'error' but first logs the message as an error.
throwError :: MonadIO m => String -> m a
throwError e = do
  textAt Error (Text.pack e)
  error e

-- | Write out what other code has left in the buffers of 'stdout' and 'stderr'.
-- Log entries do not wait there.
flush :: IO ()
flush = do
  hFlush stderr
  hFlush stdout

-- | The current local time, as in the log's entries:
-- @2026-12-22T22:32:34.123-08:00@.
getTimestamp :: IO Text
getTimestamp =
  Text.pack . formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%3Q%Ez" <$> getZonedTime

showText :: Show a => a -> Text
showText = Text.pack . show

-- | A value laid out over several lines for people to read. This takes about ten
-- times as long as 'showText'.
prettyShowText :: Show a => a -> Text
prettyShowText = Text.pack . ppShow

-- | The lowest level that is logged. This is global so that any code in 'IO' can
-- log, and it is set once, at the start of the program.
currentThreshold :: IORef Level
{-# NOINLINE currentThreshold #-}
currentThreshold = unsafePerformIO (newIORef Info)

-- | Leave out entries below a level from now on.
setThreshold :: MonadIO m => Level -> m ()
setThreshold = liftIO . writeIORef currentThreshold

-- | The lowest level that is logged.
getThreshold :: MonadIO m => m Level
getThreshold = liftIO (readIORef currentThreshold)

-- | The file that the log was redirected to. This is global because it says where
-- the process's one 'stderr' goes.
currentLogFile :: IORef (Maybe OsPath)
{-# NOINLINE currentLogFile #-}
currentLogFile = unsafePerformIO (newIORef Nothing)

-- | The file given to 'redirectToFile', if it was called.
getLogFile :: MonadIO m => m (Maybe OsPath)
getLogFile = liftIO (readIORef currentLogFile)

-- | From now on, write the log to a file, with everything else that this process
-- and the programs it runs write to 'stdout' and 'stderr'. The process's own
-- output to these handles is written out at the end of each line.
redirectToFile :: OsPath -> IO ()
redirectToFile logFile = do
  createDirectoryIfMissing True (takeDirectory logFile)
  -- Use AppendMode so that if the program is accidentally run twice
  -- with the same arguments, we don't overwrite previous log files.
  h <- openFile logFile AppendMode
  writeIORef currentLogFile (Just logFile)
  forM_ [stdout, stderr] $ \handle -> do
    hDuplicateTo h handle
    -- 'hDuplicateTo' makes it block-buffered.
    hSetBuffering handle LineBuffering
