{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE LambdaCase         #-}
{-# LANGUAGE StrictData         #-}

-- | Running one of Slurm's commands and reading what it prints.
module Hyperion.Slurm.Command
  ( CommandFailure (..)
  , runSlurmCommand
  , runSlurmCommandWithin
  ) where

import Control.Exception (IOException, try)
import System.Exit       (ExitCode (..))
import System.Process    (readProcessWithExitCode)
import System.Timeout    (timeout)

-- | Why a command gave no result.
data CommandFailure
  = -- | It could not be started.
    NotRun IOException
    -- | It ended with this exit code, having printed this output and
    -- this error output.
  | ExitedWith Int String String
    -- | It had not ended after this number of seconds, and was stopped.
  | NoAnswerWithin Int
  deriving stock (Eq, Show)

-- | What the command prints when run with the given arguments. A
-- command that has not ended after 'secondsToAnswer' is stopped.
runSlurmCommand :: FilePath -> [String] -> IO (Either CommandFailure String)
runSlurmCommand = runSlurmCommandWithin secondsToAnswer

-- | Slurm's commands answer in a second or so, and in tens of seconds
-- when its daemons are busy. One that hangs must not stop its caller
-- for good.
secondsToAnswer :: Int
secondsToAnswer = 60

-- | 'runSlurmCommand' with the given number of seconds for the command to
-- end in.
runSlurmCommandWithin :: Int -> FilePath -> [String] -> IO (Either CommandFailure String)
runSlurmCommandWithin seconds command args =
  try (timeout (seconds * 1000 * 1000) (readProcessWithExitCode command args "")) >>= \case
    Left e                                      -> pure (Left (NotRun e))
    Right Nothing                               -> pure (Left (NoAnswerWithin seconds))
    Right (Just (ExitSuccess, out, _))          -> pure (Right out)
    Right (Just (ExitFailure code, out, errors)) -> pure (Left (ExitedWith code out errors))
