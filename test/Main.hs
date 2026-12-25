{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Control.Distributed.Process.Internal.Types (LocalProcessId (..),
                                                   NodeId (..), ProcessId (..),
                                                   SendPort (..),
                                                   SendPortId (..))
import Control.Concurrent                         (threadDelay)
import Control.Concurrent.Async                   (poll, wait, withAsync)
import Control.Exception                          (bracket_, try)
import Control.Monad.IO.Class                     (liftIO)
import Control.Monad.Reader                       (ReaderT, ask, runReaderT)
import Data.List                                  (isInfixOf)
import Data.Maybe                                 (isNothing)
import Database.SQLite.Simple                     qualified as Sql
import Hyperion.Command                           (Worker (..),
                                                   hyperionWorkerCommand)
import Hyperion.Database                          qualified as DB
import Hyperion.Main                              (HyperionOpts (..),
                                                   hyperionOpts)
import Hyperion.OsPath                            (OsPath)
import Hyperion.OsString                          (OsString, fromString,
                                                   toString)
import Hyperion.ProgramId                         (ProgramId (..))
import Hyperion.ServiceId                         (ServiceId (..))
import Hyperion.Slurm.JobId                       (JobId (..))
import Hyperion.Slurm.Sbatch                      (SbatchError (..),
                                                   SbatchOptions (..),
                                                   defaultSbatchOptions,
                                                   sbatchCommand)
import Hyperion.Util                              (shellEsc)
import Hyperion.Worker                            (Service (..))
import Hyperion.WorkerCommand                     (defaultWorkerCommand,
                                                   wrapWorkerCommand)
import Network.Transport                          (EndPointAddress (..))
import Options.Applicative                        (ParserResult (..),
                                                   defaultPrefs, execParserPure,
                                                   info)
import System.Directory                           (getPermissions,
                                                   setOwnerExecutable,
                                                   setPermissions)
import System.Environment                         (getEnv, setEnv)
import System.FilePath                            ((</>))
import System.IO                                  (readFile')
import System.IO.Temp                             (withSystemTempDirectory)
import System.Process                             (readProcess)
import System.Timeout                             (timeout)
import Test.Tasty                                 (DependencyType (..),
                                                   defaultMain,
                                                   dependentTestGroup,
                                                   testGroup)
import Test.Tasty.HUnit                           (assertBool, assertFailure,
                                                   testCase,
                                                   (@?=))

-- | A worker as a master would describe it: the given service id with a
-- port of the master for worker information, logging to the given file.
exampleWorker :: ServiceId -> OsPath -> Worker
exampleWorker serviceId logFile = Worker
  { workerLogFile = logFile
  , workerService = MkService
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
commandOf :: Worker -> (OsString, [OsString])
commandOf worker =
  hyperionWorkerCommand "/bin/bfss-exe" (workerService worker) (workerLogFile worker)

-- | Parses the given arguments as hyperion's command line does.
parseWorker :: [String] -> IO Worker
parseWorker args =
  case execParserPure defaultPrefs (info (hyperionOpts (pure ())) mempty) args of
    Success (HyperionWorker worker) -> pure worker
    Success (HyperionMaster ())     -> assertFailure "parsed as a master"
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
-- arguments, one per line, to @args@ and its stdin to @script@ in the given
-- directory.
withFakeSbatch :: FilePath -> IO a -> IO a
withFakeSbatch dir go = do
  writeScript (dir </> "sbatch")
    [ "printf '%s\\n' \"$@\" > \"$(dirname \"$0\")/args\""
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
    , DB.dbRetries   = 1
    }

testMap :: DB.KeyValMap String String
testMap = DB.KeyValMap "test"

-- | Writes a row with a given time, as a program does whose clock is at that time.
insertAt :: String -> String -> String -> ReaderT DB.DatabaseConfig IO ()
insertAt time key val = DB.withConnection $ \conn -> Sql.execute conn
  "insert into hyperion_key_val (program_id, kv_map, key, val, created_at) values ('old', ?, ?, ?, ?)"
  (testMap, DB.JsonField key, DB.JsonField val, time)

-- Sequential: the sbatchCommand tests change PATH, which all tests share.
main :: IO ()
main = defaultMain $ dependentTestGroup "hyperion" AllFinish
  [ testGroup "hyperionWorkerCommand parses back into the same worker"
    [ testCase "log file in a job's log directory" $ do
        let worker = exampleWorker (ServiceId "gd")
              "/expanse/lustre/scratch/dsd/temp_project/logs/2026-10/GjiQl/0/exp-8-21.53.log"
        parsed <- parseWorker (map toString (snd (commandOf worker)))
        parsed @?= worker
    , testCase "through sh, log file path with spaces" $
        withTestDir $ \dir -> do
          printArgs <- writePrintArgs dir
          let worker = exampleWorker (ServiceId "AAAAAAAAAAJlbQ") "/tmp/a log dir/worker 1.log"
          parsed <- parseWorker =<< argsAfterShell printArgs (snd (commandOf worker))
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
                , scriptPreamble = Just "echo pre; echo amble"
                }
          jobId <- sbatchCommand opts (fromString printArgs) trickyArgs
          jobId @?= JobId "42"
          sbatchArgs <- lines <$> readFile' (dir </> "args")
          sbatchArgs @?=
            [ "--job-name", "it's a job", "-D", jobDir, "--nodes", "1"
            , "--ntasks-per-node", "1", "--time", "24:00:00", "--no-requeue" ]
          printed <- readProcess "sh" [dir </> "script"] ""
          lines printed @?= ["pre", "amble"] ++ map toString trickyArgs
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
              inTime <- timeout 5000000 (wait insertion)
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
  , testGroup "worker commands"
    [ testCase "defaultWorkerCommand runs the executable itself" $
        defaultWorkerCommand command @?= command
    , testCase "wrapWorkerCommand puts a program in front" $
        wrapWorkerCommand "/usr/bin/numactl" ["--interleave=all"] command
          @?= ("/usr/bin/numactl", ["--interleave=all", "/bin/bfss-exe", "worker", "--logFile", "w.log"])
    ]
  ]
  where
    command = ("/bin/bfss-exe", ["worker", "--logFile", "w.log"])
