{-# OPTIONS_GHC -fplugin=Hyperion.Static.Plugin #-}
{-# LANGUAGE DeriveAnyClass        #-}
{-# LANGUAGE DerivingStrategies    #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase            #-}
{-# LANGUAGE NoFieldSelectors      #-}
{-# LANGUAGE OverloadedRecordDot   #-}
{-# LANGUAGE OverloadedStrings     #-}
{-# LANGUAGE StaticPointers        #-}
{-# LANGUAGE StrictData            #-}

-- | Programs that are not part of the Haskell code: what a site says
-- about each, and the one way they are started.
--
-- A site says where a program is and which environment variables it
-- needs ('Program'), and which program starts others on the tasks of a
-- job ('MpiLauncher'): its words for a number of processes, and whether to
-- try again when it could not start a program ('LaunchRetry'). It never
-- sees a program's arguments and is never the process that runs it: there
-- are no launch scripts. Nothing is loaded when a program starts, so a
-- program must find its libraries by itself, from the paths recorded in it
-- when it was built.
module Hyperion.Program
  ( -- * What a site says
    Program (..)
  , program
  , MpiLauncher (..)
  , LaunchRetry (..)
  , srunLauncher
  , Processes (..)
  , findMissingPrograms
    -- * Starting a program
  , Command (..)
  , command
  , mpiCommand
  , run
  , runExpecting
  , runWritingTo
  , runReadingOutput
  , ProgramError (..)
  ) where

import Control.Concurrent         (threadDelay)
import Control.Concurrent.Async   (wait, withAsync)
import Control.Exception          (Exception, IOException, bracketOnError,
                                   handleJust, throwIO, try)
import Control.Monad              (filterM, void)
import Data.Aeson                 (FromJSON, ToJSON, (.=))
import Data.Binary                (Binary)
import Data.Binary.Instances.Time ()
import Data.ByteString            (ByteString)
import Data.ByteString            qualified as ByteString
import Data.Map.Strict            (Map)
import Data.Map.Strict            qualified as Map
import Data.Time.Clock            (NominalDiffTime, diffUTCTime, getCurrentTime)
import GHC.Generics               (Generic)
import GHC.IO.Exception           (IOErrorType (ResourceVanished))
import Hyperion.Log               qualified as Log
import Hyperion.OsPath            (OsPath, isAbsolute)
import Hyperion.OsString          (OsString, fromString, toString)
import Hyperion.Static            (Dict (..), Static (..))
import Hyperion.Util              (nominalDiffTimeToMicroseconds)
import System.Directory.OsPath    qualified as Directory
import System.Environment         (getEnvironment)
import System.Exit                (ExitCode (..))
import System.IO                  (Handle, hClose)
import System.IO.Error            (ioeGetErrorType)
import System.Process             (CreateProcess (..), StdStream (..),
                                   cleanupProcess, createProcess_, proc,
                                   waitForProcess, withCreateProcess)

-- | An external program at one site.
data Program = MkProgram
  { -- | The absolute path of the program's file.
    executable           :: OsPath
    -- | Set for the program in addition to the environment of the job it
    -- runs in. A variable named here replaces one of the same name there.
  , environmentVariables :: Map OsString OsString
  }
  deriving stock (Eq, Ord, Show, Generic)
  deriving anyclass (Binary, ToJSON, FromJSON, Static Binary)

-- | A program that needs no environment variables of its own.
program :: OsPath -> Program
program path = MkProgram { executable = path, environmentVariables = Map.empty }

-- | The program that starts another on the tasks of the job it is called
-- in, such as @srun@ or @mpirun@.
data MpiLauncher = MkMpiLauncher
  { program       :: Program
    -- | The site's arguments for the launcher, which come before the
    -- program to start. With these alone the launcher must start one
    -- process on every task of the job.
  , arguments     :: [OsString]
    -- | The launcher's option for the number of processes to start on
    -- each node of the job, such as @--ntasks-per-node@ for @srun@ and
    -- @--npernode@ for Open MPI's @mpirun@. The number follows it as the
    -- next argument.
  , perNodeOption :: OsString
    -- | The launcher's option for the number of processes to start in
    -- all, such as @-n@. The number follows it as the next argument.
  , totalOption   :: OsString
    -- | For a site whose launcher sometimes fails to start a program.
  , launchRetry   :: Maybe LaunchRetry
  }
  deriving stock (Eq, Ord, Show, Generic)
  deriving anyclass (Binary, ToJSON, FromJSON, Static Binary)

-- | How to try again when a launcher could not start a program. A program
-- that was started and then failed is not run again: it would most likely
-- fail in the same way, and its error would be reported only after the last
-- run.
data LaunchRetry = MkLaunchRetry
  { -- | The exit code with which the launcher says that it could not start
    -- the program. It must be one that no program ends with.
    launchFailedCode :: Int
    -- | How long to wait before the second attempt, the third, and so on:
    -- there is at most one more attempt than there are waits.
  , waits            :: [NominalDiffTime]
  }
  deriving stock (Eq, Ord, Show, Generic)
  deriving anyclass (Binary, ToJSON, FromJSON, Static Binary)

-- | Slurm's @srun@, with the site's arguments for it, trying again after
-- each of the waits when Slurm could not start the program.
--
-- By default @srun@ ends with 1 both when Slurm refuses to start a program
-- and when the program ends with 1. Here the variable @SLURM_EXIT_ERROR@
-- gives Slurm's own errors another code. An MPI library that fails while the
-- program starts up is a failure of the program, not one of Slurm's. So may be a
-- launch that fails on only one of several nodes, and then it is not tried again.
srunLauncher :: Program -> [OsString] -> [NominalDiffTime] -> MpiLauncher
srunLauncher srun arguments waits = MkMpiLauncher
  { program = MkProgram
      { executable = srun.executable
      , environmentVariables = Map.insert "SLURM_EXIT_ERROR"
          (fromString (show slurmErrorCode)) srun.environmentVariables
      }
  , arguments = arguments
  , perNodeOption = "--ntasks-per-node"
  , totalOption = "-n"
  , launchRetry = Just MkLaunchRetry { launchFailedCode = slurmErrorCode, waits = waits }
  }
  where
    -- Not a small number, which a program may use, nor 128 plus a common
    -- signal, nor 253, which srun uses when memory runs out.
    slurmErrorCode = 213

-- | How many processes a launcher starts.
data Processes
  = -- | One on every task of the job.
    OnePerTask
    -- | This many on each node of the job, for a program that needs more
    -- memory for a process than a task of the job has.
  | PerNode Int
    -- | One in all.
  | Single
  deriving stock (Eq, Ord, Show, Generic)
  deriving anyclass (Binary, ToJSON, FromJSON, Static Binary)

-- | Those of the given programs that cannot be started: the path is not
-- absolute, or there is no file there that may be executed. A master
-- asks this of its site's programs before it submits a job.
findMissingPrograms :: [Program] -> IO [Program]
findMissingPrograms = filterM (fmap not . canStart)
  where
    canStart p
      | not (isAbsolute p.executable) = pure False
      | otherwise = Directory.doesFileExist p.executable >>= \case
          False -> pure False
          True  -> Directory.executable <$> Directory.getPermissions p.executable

-- | A program with its arguments, ready to be started.
data Command = MkCommand
  { -- | What does the work, also if a launcher starts it.
    program              :: OsPath
    -- | What is started: the program or its launcher.
  , executable           :: OsPath
  , arguments            :: [OsString]
  , environmentVariables :: Map OsString OsString
    -- | Whether to run the command again when its launcher could not start
    -- the program. 'Nothing' for a command without a launcher.
  , launchRetry          :: Maybe LaunchRetry
  }
  deriving stock (Eq, Show)

-- | The program with the given arguments, as one process, run once.
command :: Program -> [OsString] -> Command
command p arguments = MkCommand
  { program = p.executable
  , executable = p.executable
  , arguments = arguments
  , environmentVariables = p.environmentVariables
  , launchRetry = Nothing
  }

-- | The program with the given arguments, started by the launcher as
-- that many processes in the job. The launcher's variables and the
-- program's are both set; where both name a variable, the program's
-- value is used.
mpiCommand :: MpiLauncher -> Processes -> Program -> [OsString] -> Command
mpiCommand launcher processes p arguments = MkCommand
  { program = p.executable
  , executable = launcher.program.executable
  , arguments = launcher.arguments <> howMany <> [p.executable] <> arguments
  , environmentVariables = p.environmentVariables <> launcher.program.environmentVariables
  , launchRetry = launcher.launchRetry
  }
  where
    howMany = case processes of
      OnePerTask -> []
      PerNode n  -> [launcher.perNodeOption, fromString (show n)]
      Single     -> [launcher.totalOption, "1"]

-- | Why a command gave no result.
data ProgramError
  = -- | It could not be started.
    NotStarted Command IOException
    -- | It ended with this exit code, in its last run if it was run more
    -- than once.
  | Failed Command Int
  deriving stock (Eq, Show)
  deriving anyclass (Exception)

-- | Run the command to its end. What it prints goes where this
-- process's output goes. Throws a 'ProgramError' if it cannot be started
-- or ends with a failure; when the launcher could not start the program,
-- that is after the further attempts its 'launchRetry' asks for.
--
-- If the caller is stopped, the command is told to end (SIGTERM), and 'run'
-- does not wait until it has. What a launcher then does with the processes
-- it started is up to it: Open MPI's @mpirun@ (5.0.11) leaves them running
-- for a while.
run :: Command -> IO ()
run = void . runWith [] Inherit

-- | 'run', with what the command prints, errors included, written to
-- the handle, one attempt after the other. The handle is left open.
runWritingTo :: Handle -> Command -> IO ()
runWritingTo handle = void . runWith [] (UseHandle handle)

-- | 'run', for a program that also answers through its exit code: a run
-- that ends with one of the given codes is not a failure. It is not run
-- again and nothing is thrown, and the code is returned.
--
-- TODO: THIS IS A HACK, TO BE REMOVED. A program should end with a failure
-- only when it has failed, and say everything else in what it writes. This
-- function is here for a program that does not, and goes when that program
-- is patched: see the function's callers for which one.
runExpecting :: [Int] -> Command -> IO ExitCode
runExpecting expected = runWith expected Inherit

runWith :: [Int] -> StdStream -> Command -> IO ExitCode
runWith expected output c = do
  process <- makeProcess c
  fmap fst $ runAttemptsExpecting expected c $ do
    -- withCreateProcess would close the caller's handle, which the caller
    -- goes on writing to.
    bracketOnError
      (createProcess_ "Hyperion.Program.run" process
        { std_out = output, std_err = output, delegate_ctlc = True })
      cleanupProcess
      (\(_, _, _, handle) -> (, ()) <$> waitForProcess handle)

-- | Run the command to its end with the given bytes as its standard
-- input, and return the bytes it prints. Its error output goes where
-- this process's does. Throws a 'ProgramError' like 'run'; each further
-- attempt gets the same input, and the bytes of the run that succeeds are
-- returned.
runReadingOutput :: Command -> ByteString -> IO ByteString
runReadingOutput c input = do
  process <- makeProcess c
  runAttempts c $
    withCreateProcess process { std_in = CreatePipe, std_out = CreatePipe } $
    \maybeIn maybeOut _ handle -> case (maybeIn, maybeOut) of
      (Just hIn, Just hOut) ->
        withAsync (writeInput hIn) $ \writing -> do
          out <- ByteString.hGetContents hOut
          wait writing
          exit <- waitForProcess handle
          pure (exit, out)
      _ -> throwIO (userError "Hyperion.Program.runReadingOutput: no pipe to the process")
  where
    -- A program may end without reading all of its input.
    writeInput h = ignoringClosedPipe (ByteString.hPut h input >> hClose h)
    ignoringClosedPipe = handleJust
      (\e -> if ioeGetErrorType e == ResourceVanished then Just () else Nothing)
      pure

-- | Run the process to its end, saying in the log what is run and how long
-- it took, and turn a failure into a 'ProgramError'. When the launcher could
-- not start the program, try again as the command's 'launchRetry' says.
runAttempts :: Command -> IO (ExitCode, a) -> IO a
runAttempts c = fmap snd . runAttemptsExpecting [] c

-- | 'runAttempts', where a run that ends with one of the given exit codes
-- is not a failure (see 'runExpecting').
runAttemptsExpecting :: [Int] -> Command -> IO (ExitCode, a) -> IO (ExitCode, a)
runAttemptsExpecting expected c start = attempt (maybe [] (.waits) c.launchRetry)
  where
    attempt waits = do
      Log.info "Running" (c.executable, c.arguments)
      began <- getCurrentTime
      result <- try start
      ended <- getCurrentTime
      case (result, waits) of
        (Left (e :: IOException), _) -> throwIO (NotStarted c e)
        (Right (ExitFailure code, a), _) | code `elem` expected -> do
          logRan code (diffUTCTime ended began)
          pure (ExitFailure code, a)
        (Right (ExitFailure code, _), next : later) | Just code == launchFailedCode -> do
          Log.warn
            "Could not start the program, to be tried again (launcher, exit code, seconds to wait)"
            (c.executable, code, realToFrac next :: Double)
          threadDelay (nominalDiffTimeToMicroseconds next)
          attempt later
        (Right (ExitFailure code, _), _) -> throwIO (Failed c code)
        (Right (ExitSuccess, a), _) -> do
          logRan 0 (diffUTCTime ended began)
          pure (ExitSuccess, a)
    logRan :: Int -> NominalDiffTime -> IO ()
    logRan code duration = Log.event "Ran"
      [ "program"  .= c.program
      , "exitCode" .= code
      , "seconds"  .= duration
      ]
    launchFailedCode = (.launchFailedCode) <$> c.launchRetry

-- | The process of a command, in this process's environment with the
-- command's variables added.
makeProcess :: Command -> IO CreateProcess
makeProcess c = do
  environment <-
    if Map.null c.environmentVariables
    then pure Nothing
    else Just . withVariables <$> getEnvironment
  pure (proc (toString c.executable) (map toString c.arguments)) { env = environment }
  where
    -- What is inherited is passed on as it is: an 'OsString' cannot hold a
    -- value that is not text.
    withVariables inherited = own <> filter ((`notElem` map fst own) . fst) inherited
    own = [ (toString name, toString value) | (name, value) <- Map.toList c.environmentVariables ]
