{-# LANGUAGE DerivingStrategies  #-}
{-# LANGUAGE LambdaCase          #-}
{-# LANGUAGE NoFieldSelectors    #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE TypeOperators       #-}

module Hyperion.Util where

import Control.Concurrent         (threadDelay)
import Control.Concurrent.Async   qualified as Async
import Control.Exception          (IOException)
import Control.Monad              (liftM2, replicateM, (<=<))
import Control.Monad.Catch        (MonadCatch, SomeException, handle, try)
import Control.Monad.IO.Class     (MonadIO, liftIO)
import Data.Aeson                 (Series, (.=))
import Data.Base64.Types          qualified as B64
import Data.Binary                (Binary, Word64, decodeOrFail, encode)
import Data.ByteString.Base64.URL qualified as B64URL
import Data.ByteString.Conversion (fromByteString, toByteString')
import Data.ByteString.Lazy       qualified as BL
import Data.Constraint            (Constraint, Dict (..))
import Data.IORef                 (IORef, atomicModifyIORef', newIORef)
import Data.List                  (intersperse)
import Data.Maybe                 (fromJust, fromMaybe, listToMaybe)
import Data.Text                  (Text)
import Data.Text                  qualified as Text
import Data.Text.Lazy             qualified as LazyText
import Data.Time.Clock            (NominalDiffTime)
import Data.Vector                qualified as V
import Hyperion.CommandLine       (CommandLine (..))
import Hyperion.Log               qualified as Log
import Hyperion.OsPath            (OsPath, replaceDirectory)
import Hyperion.OsString          (OsString, encodeUtf, hashBase64SafeOsString,
                                   toString)
import Network.Mail.Mime          (Address (..), renderSendMail, simpleMail')
import Numeric                    (showIntAtBase)
import System.Directory.OsPath    (copyFile, createDirectoryIfMissing)
import System.IO                  (readFile')
import System.IO.Unsafe           (unsafePerformIO)
import System.OsString            qualified as OsString
import System.Posix.Files         (readSymbolicLink)
import System.Process             (callProcess)
import System.Random              (randomRIO)
import System.RUsage              qualified as RUsage
import Text.ShellEscape           qualified as Esc

-- | An opaque type representing a unique object. Only guaranteed to
-- be unique in one instance of a running program. For example, if we
-- allowed Unique's to be serialized and sent across the wire, or
-- stored and retrieved from a database, they would no longer be
-- guaranteed to be unique.
newtype Unique = MkUnique Integer
  deriving (Eq, Ord)

-- | A Unique can be rendered to a unique string of the characters
-- [0-9a-zA-Z]. This is used in Hyperion.Remote to generate new
-- ServiceId's.
instance Show Unique where
  show (MkUnique c) = showIntAtBase (fromIntegral (V.length chars)) ((chars V.!) . fromIntegral) c ""
    where
      chars = V.fromList $ ['0'..'9'] ++ ['a'..'z'] ++ ['A'..'Z']

uniqueSource :: IORef Integer
uniqueSource = unsafePerformIO (newIORef 0)
{-# NOINLINE uniqueSource #-}

-- | Get a new Unique.
newUnique :: IO Unique
newUnique = fmap MkUnique $ atomicModifyIORef' uniqueSource $ \c -> (c+1,c)

----------------- base64 encoding ----------------------

encodeBinaryToBase64 :: Binary a => a -> OsString
encodeBinaryToBase64 = fromJust . fromByteString . B64.extractBase64 . B64URL.encodeBase64' . BL.toStrict . encode

decodeBinaryFromBase64 :: Binary a => OsString -> Either String a
decodeBinaryFromBase64 s =
  case B64URL.decodeBase64Untyped (toByteString' s) of
    Left err -> Left (Text.unpack err)
    Right bs -> case decodeOrFail (BL.fromStrict bs) of
      Right (_, _, a)  -> Right a
      Left (_, _, err) -> Left err

----------------- Misc ----------------------

-- | 'IO' action that returns a random string of given length
randomString :: Int -> IO String
randomString len = replicateM len $ toAlpha <$> randomRIO (0, 51)
  where toAlpha n | n < 26    = toEnum (n + fromEnum 'A')
                  | otherwise = toEnum (n - 26 + fromEnum 'a')

-- | 'IO' action that returns a random string of given length
randomOsString :: Int -> IO OsString
randomOsString = encodeUtf <=< randomString

-- | How often something that can fail is tried before its failure counts.
data Attempts
  = Forever
  | -- | This many times in all, the first one included. It is always tried once.
    AtMost Int
  deriving stock (Eq, Show)

-- | How a connection to something that was started is waited for.
data ConnectionAttempts = MkConnectionAttempts
  { -- | How long it may take to connect. After that it is given up.
    timeout  :: NominalDiffTime
    -- | How often one is started, if those before did not connect in time.
  , attempts :: Attempts
  }
  deriving stock (Eq, Show)

-- | @retryRepeated attempts doTry m@ runs @m@ until it succeeds, or for the given number
-- of times. Every run but the last allowed one is @doTry m@, where a failure is a 'Left'
-- value, and is followed by a random wait of 15 to 90 seconds. The last one is @m@ itself,
-- so its failure is the caller's.
retryRepeated
  :: (Show e, MonadIO m)
  => Attempts
  -> (m a -> m (Either e a))
  -> m a
  -> m a
retryRepeated attempts doTry m = case attempts of
  Forever            -> tryThen attempts
  AtMost n | n > 1   -> tryThen (AtMost (n - 1))
           | otherwise -> m
  where
    tryThen attemptsLeft = doTry m >>= \case
      Left e  -> wait e >> retryRepeated attemptsLeft doTry m
      Right b -> return b
    wait e = do
      t <- liftIO $ randomRIO (15, 90)
      Log.warn "Unsuccessful" MkFailedAttempt { failure = e, secondsToWait = t }
      liftIO $ threadDelay $ t*1000*1000

-- | What is known after an attempt that failed.
data FailedAttempt e = MkFailedAttempt
  { failure       :: e
    -- | The time until the next attempt.
  , secondsToWait :: Int
  } deriving stock (Show)

-- | @retryExponential doTry m@ tries to run @doTry m@. After the n-th
-- successive failure, it waits time 2^n*t0, where t0 is a randomly
-- chosen time between 10 and 20 seconds. Unlike 'retryRepeated',
-- 'retryExponential' never eventually throws an exception, so it
-- should only be used when the only way to recover from the exception
-- without the whole program crashing is to retry until things
-- work. Typically this means it should only be used in the master
-- process.
retryExponential
  :: MonadIO m
  => (m a -> m (Either e a))
  -> (FailedAttempt e -> m ())
  -> m a
  -> m a
retryExponential doTry handleErr m = go 1
  where
    go timeMultiplier = doTry m >>= \case
      Left e  -> wait timeMultiplier e >> go (2*timeMultiplier)
      Right b -> return b
    wait timeMultiplier e = do
      t <- liftIO . fmap (* timeMultiplier) $ randomRIO (10, 20)
      handleErr MkFailedAttempt { failure = e, secondsToWait = t }
      liftIO $ threadDelay $ t*1000*1000

-- | Catch any exception, log it, and return as a string. In this
-- way, errors will be logged by the worker where they occurred,
-- and also sent up the tree.
tryLogException :: (MonadCatch m, MonadIO m) => m b -> m (Either String b)
tryLogException go = try go >>= \case
  Left (e :: SomeException) -> do
    Log.err e
    return (Left (show e))
  Right b ->
    return (Right b)

-- | Send an email to 'toAddr' with the given 'subject' and 'body'.
emailMessage
  :: MonadIO m
  => Text
  -> Text
  -> Text
  -> m ()
emailMessage toAddr subject body = liftIO $ renderSendMail mail
  where
    mail      = simpleMail' toAddr' fromAddr' subject (LazyText.fromStrict body)
    toAddr'   = Address Nothing toAddr
    fromAddr' = Address (Just "Hyperion") toAddr

-- | Send an email to 'toAddr' showing the object 'a'. The subject
-- line is "msg: ...", where 'msg' is the first argument and "..." is
-- the first 40 characters of 'show a'.
email :: (Show a, MonadIO m) => Text -> Text -> a -> m ()
email msg toAddr a = emailMessage toAddr subject body
  where
    subject = "[Hyperion] " <> msg <> ": " <> Text.take 40 (Text.pack (show a))
    body = Log.prettyShowText a

-- | Send an email with msg "Error"
emailError :: (Show a, MonadIO m) => Text -> a -> m ()
emailError = email "Error"

-- | Takes a path and a list of 'String' arguments, shell-escapes the path and
-- the arguments, and combines everything into a single string.
shellEsc :: OsPath -> [OsString] -> OsString
shellEsc cmd args = mconcat $ intersperse " " $ map esc (cmd : args) where
  -- Esc.sh turns "" into nothing, which would drop the argument
  esc ""  = "''"
  esc arg = fromMaybe (error $ show arg) $
    fromByteString $ Esc.bytes $ Esc.sh $ toByteString' arg

----------------- Time ----------------------

minute :: NominalDiffTime
minute = 60

hour :: NominalDiffTime
hour = 60*minute

day :: NominalDiffTime
day = 24*hour

nominalDiffTimeToMicroseconds :: NominalDiffTime -> Int
nominalDiffTimeToMicroseconds t = ceiling (t*1000*1000)

----------------- Filesystem ----------------------

myExecutable :: IO OsPath
myExecutable = encodeUtf =<< readSymbolicLink "/proc/self/exe"

-- | Determine the path to this executable and save a copy to the specified dir
-- with a string appended to filename.
savedExecutable
  :: OsPath
  -> OsString -- ^ the string to append
  -> IO OsPath
savedExecutable dir idString = do
  selfExec <- myExecutable
  createDirectoryIfMissing True dir
  let savedExec = replaceDirectory (selfExec <> "-" <> idString) dir
  copyFile selfExec savedExec
  return savedExec

-- | Replaces all non-allowed characters by @\'_\'@. Allowed characters are alphanumerics and .,-,_
sanitizeFileString :: OsString -> OsString
sanitizeFileString = OsString.pack . map sanitizeChar . OsString.unpack
  where
    sanitizeChar c = if c `notElem` allowed then OsString.unsafeFromChar '_' else c
    allowed = map OsString.unsafeFromChar $ ['a'..'z'] ++ ['A'..'Z'] ++ ['0'..'9'] ++ ".-_"

-- | Truncates a string to a string of at most given length, replacing dropped
-- characters by a hash. The hash takes up 43 symbols,
-- so asking for a smaller length will still return 43 symbols.
hashTruncateString :: Int -> OsString -> OsString
hashTruncateString len s | length (OsString.unpack s) <= len = s
hashTruncateString len s =
  prefix <> (if numTake > 0 then "-" else "") <> hString
  where
    numTake = len - 44
    prefix = OsString.pack $ take numTake $ OsString.unpack s
    suffix = OsString.pack $ drop numTake $ OsString.unpack s
    hString  = hashBase64SafeOsString suffix

-- | Synonim for @'hashTruncateString' 230@
hashTruncateFileName :: OsString -> OsString
hashTruncateFileName = hashTruncateString 230

-- | Turn an expression with a constraint into a function of an
-- explicit dictionary
withDict :: forall (c :: Constraint) r . (c => r) -> Dict c -> r
withDict r Dict = r

----------- Running local commands ------------

-- | Run the given command in a child thread. Async.link ensures that
-- exceptions from the child are propagated to the parent. Note that
-- this includes any time the given process exits with a nonzero exit
-- code (which triggers an exception in callProcess).
--
-- NB: Previously, this function used 'System.Process.createProcess'
-- and discarded the resulting 'ProcessHandle'. This could result in
-- "insufficient resource" errors for OS threads. Hopefully the
-- current implementation avoids this problem.
--
-- NB2: Async documentation recommends using 'withAsync', however the
-- behavior of that function is different, and it would cancel the
-- 'Async' on return from 'link'.
runCmdLocalAsync :: CommandLine -> IO ()
runCmdLocalAsync command =
  Async.async (callProcess (toString command.executable) (map toString command.arguments))
    >>= Async.link

-- | Run the given command and log the command. This is suitable
-- for running on remote machines so we can keep track of what is
-- being run where.
runCmdLocalLog :: CommandLine -> IO ()
runCmdLocalLog c = do
  Log.info "Running command" c
  runCmdLocalAsync c

----------------- Memory ----------------------

-- | The peak resident set size on the @VmHWM@ line of a @/proc/<pid>/status@
-- text, in kilobytes; 'Nothing' if there is no such line.
parseVmHWM :: String -> Maybe Word64
parseVmHWM status = listToMaybe
  [ kb
  | line <- lines status
  , ("VmHWM:" : kbText : _) <- [words line]
  , (kb, "") <- reads kbText :: [(Word64, String)]
  ]

-- | Peak resident set size of this process, in kilobytes, from @VmHWM@ in
-- @/proc/self/status@; 'Nothing' where that file or line is missing (not
-- Linux).
--
-- VmHWM stands for Virtual memory high-water mark
-- Preferred over @ru_maxrss@ from 'RUsage.get': @VmHWM@ belongs to the
-- current program image and starts from zero at @exec@, whereas Linux folds
-- the pre-exec image's high-water mark into @ru_maxrss@, so a worker spawned
-- on the master's own node inherits the master's peak as a floor and every
-- task there reports at least the master's size.
-- See https://github.com/davidsd/hyperion/issues/4
getVmHWM :: IO (Maybe Word64)
getVmHWM = handle (\(_ :: IOException) -> pure Nothing) $
  parseVmHWM <$> readFile' "/proc/self/status"

-- | The largest peak RSS (in kilobytes) reached by this process.
-- Use VmHWM when available (Linux), ru_maxrss otherwise.
-- NB: ru_maxrss may be wrong (inherited from parent)
-- if the process was forked from another Haskell process.
-- See https://github.com/davidsd/hyperion/issues/3
-- and https://github.com/davidsd/hyperion/issues/4
peakResidentSetSizeSelf :: IO Word64
peakResidentSetSizeSelf = do
  rSelf <- RUsage.get RUsage.Self
  fromMaybe rSelf.maxResidentSetSize <$> getVmHWM

-- | The largest peak RSS (in kilobytes)
-- reached by this by any one of its reaped children
-- NB: it's a maximum, not a sum, and blind to children that have not been waited for.
-- NB: RSS may be wrong (inherited from parent) if the child is the same Haskell process forked from parent.
-- See https://github.com/davidsd/hyperion/issues/3
-- and https://github.com/davidsd/hyperion/issues/4
peakResidentSetSizeChildren :: IO Word64
peakResidentSetSizeChildren = (.maxResidentSetSize) <$> RUsage.get RUsage.Children

-- | The largest peak RSS (in kilobytes)
-- reached by this process or by any one of its reaped children
-- NB: it's a maximum, not a sum, and blind to children that have not been waited for.
peakResidentSetSizeSelfOrChildren :: IO Word64
peakResidentSetSizeSelfOrChildren = liftM2 max peakResidentSetSizeSelf peakResidentSetSizeChildren

-- | The peak memory of this process, and the largest of the programs it ran that have
-- ended, as fields of a log entry.
getMemoryFields :: IO [Series]
getMemoryFields = do
  selfMaxRSS     <- peakResidentSetSizeSelf
  childrenMaxRSS <- peakResidentSetSizeChildren
  pure
    [ "maxResidentBytes"         .= (selfMaxRSS * 1024)
    , "childrenMaxResidentBytes" .= (childrenMaxRSS * 1024)
    ]
