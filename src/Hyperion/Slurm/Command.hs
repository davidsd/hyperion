{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE LambdaCase         #-}
{-# LANGUAGE NoFieldSelectors   #-}
{-# LANGUAGE StrictData         #-}

-- | Running one of Slurm's commands and reading what it prints.
module Hyperion.Slurm.Command
  ( CommandFailure (..)
  , runSlurmCommand
  , runSlurmCommandWithin
  ) where

import Control.Exception (IOException, try)
import Data.Time.Clock   (NominalDiffTime)
import Hyperion.Util     (nominalDiffTimeToMicroseconds)
import System.Exit       (ExitCode (..))
import System.Process    (readProcessWithExitCode)
import System.Timeout    (timeout)

-- | Why a command gave no result.
data CommandFailure
  = -- | It could not be started.
    NotRun IOException
    -- | It ended with a failure.
  | ExitedWith { exitCode :: Int, stdout :: String, stderr :: String }
    -- | It had not ended after this time, and was stopped.
  | NoAnswerWithin NominalDiffTime
  deriving stock (Eq, Show)

-- | What the command prints when run with the given arguments. A
-- command that has not ended after 'timeToAnswer' is stopped.
runSlurmCommand :: FilePath -> [String] -> IO (Either CommandFailure String)
runSlurmCommand = runSlurmCommandWithin timeToAnswer

-- | Slurm's commands answer in a second or so, and in tens of seconds
-- when its daemons are busy. One that hangs must not stop its caller
-- for good.
timeToAnswer :: NominalDiffTime
timeToAnswer = 60

-- | 'runSlurmCommand' with the given time for the command to end in.
runSlurmCommandWithin
  :: NominalDiffTime -> FilePath -> [String] -> IO (Either CommandFailure String)
runSlurmCommandWithin limit command args =
  try runWithin >>= \case
    Left e                                      -> pure (Left (NotRun e))
    Right Nothing                               -> pure (Left (NoAnswerWithin limit))
    Right (Just (ExitSuccess, out, _))          -> pure (Right out)
    Right (Just (ExitFailure code, out, errors)) ->
      pure (Left ExitedWith { exitCode = code, stdout = out, stderr = errors })
  where
    runWithin = timeout (nominalDiffTimeToMicroseconds limit) $
      readProcessWithExitCode command args ""
