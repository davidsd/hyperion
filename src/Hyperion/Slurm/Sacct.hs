{-# LANGUAGE DeriveAnyClass      #-}
{-# LANGUAGE DerivingStrategies  #-}
{-# LANGUAGE LambdaCase          #-}
{-# LANGUAGE NoFieldSelectors    #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE StrictData          #-}

-- | What Slurm's accounting (@sacct@) says about jobs: whether each has
-- ended, how long it ran, and the figure Slurm bills it by.
module Hyperion.Slurm.Sacct
  ( JobAccount (..)
  , JobState (..)
  , SacctError (..)
  , getJobAccounts
  , checkSacctAnswers
  , parseJobAccounts
  ) where

import Control.Exception      (Exception, throwIO)
import Data.Attoparsec.Text   (Parser, char, decimal, endOfInput, isEndOfLine,
                               parseOnly, skipWhile, takeWhile1)
import Data.Attoparsec.Text   qualified as Attoparsec
import Data.Bifunctor         (first)
import Data.Char              (isAsciiUpper)
import Data.List.NonEmpty     (NonEmpty)
import Data.List.NonEmpty     qualified as NonEmpty
import Data.Map.Strict        (Map)
import Data.Map.Strict        qualified as Map
import Data.Text              (Text)
import Data.Text              qualified as T
import Data.Time.Clock        (NominalDiffTime)
import Hyperion.Slurm.Command (CommandFailure, runSlurmCommand)
import Hyperion.Slurm.JobId   (JobNumber (..), jobNumberText)

-- | Whether a job has ended.
data JobState
  = -- | Waiting in the queue, running, or between the two (suspended,
    -- requeued, being resized).
    NotEnded
    -- | With Slurm's word for how it ended, such as @COMPLETED@ or
    -- @TIMEOUT@ (see @man sacct@, \"JOB STATE CODES\").
  | Ended Text
  deriving stock (Eq, Show)

-- | What the accounting says about one job.
data JobAccount = MkJobAccount
  { state     :: JobState
    -- | How long the job has run; zero for a job that has not started.
  , elapsed   :: NominalDiffTime
    -- | The figure Slurm bills the job by for each second it runs: that
    -- of the resources allocated to the job or, for a job that has none
    -- yet, of the resources it asked for. It is the number of CPUs
    -- unless the cluster weights it ('Hyperion.Slurm.BillingWeights').
  , billing   :: Integer
    -- | The partition the job is in, whose weights the figure is made
    -- with.
  , partition :: Text
  } deriving stock (Eq, Show)

data SacctError
  = -- | @sacct@ could not be run, failed, or did not end.
    SacctFailed CommandFailure
    -- | A line that @sacct@ printed is not a job's account.
  | SacctUnreadable { line :: Text, problem :: String }
  deriving stock (Eq, Show)
  deriving anyclass (Exception)

-- | The accounts of the given jobs. A job that the accounting does not
-- have (it lags a submission by a few seconds) is not in the result.
-- Throws 'SacctError'.
getJobAccounts :: NonEmpty JobNumber -> IO (Map JobNumber JobAccount)
getJobAccounts jobs = runSlurmCommand "sacct" args >>= \case
  Left failure -> throwIO (SacctFailed failure)
  Right out    -> either throwIO pure (parseJobAccounts (T.pack out))
  where
    -- One line for each job as a whole (no steps), without a header, as
    -- @JobIDRaw|State|ElapsedRaw|Partition|ReqTRES|AllocTRES@.
    args =
      [ "--allocations", "--noheader", "--parsable2"
      , "--format", "JobIDRaw,State,ElapsedRaw,Partition,ReqTRES,AllocTRES"
      , "--jobs", T.unpack (T.intercalate "," (map jobNumberText (NonEmpty.toList jobs)))
      ]

-- | Throws 'SacctError' unless Slurm's accounting can be asked. A
-- program whose jobs are counted by the accounting calls this before it
-- submits one.
checkSacctAnswers :: IO ()
checkSacctAnswers = runSlurmCommand "sacct" args >>= \case
  Left failure -> throwIO (SacctFailed failure)
  Right _      -> pure ()
  where
    -- About one job, whichever: an accounting that cannot be read fails
    -- for any job, and for a job it does not have @sacct@ prints nothing.
    args = ["--allocations", "--noheader", "--parsable2", "--format", "JobIDRaw", "--jobs", "1"]

-- | Reads the lines @JobIDRaw|State|ElapsedRaw|Partition|ReqTRES|AllocTRES@
-- of @sacct --parsable2@, such as
--
-- > 30632|COMPLETED|114|main|billing=1,cpu=1,mem=2500M,node=1|billing=2,cpu=2,mem=5000M,node=1
-- > 30636|CANCELLED by 1005|0|main|billing=1,cpu=1,mem=2500M,node=1|
--
-- A state that is not one of Slurm's is an error, so that no job is
-- taken to have ended, or not, by mistake.
parseJobAccounts :: Text -> Either SacctError (Map JobNumber JobAccount)
parseJobAccounts = fmap Map.fromList . traverse lineAccount . T.lines
  where
    lineAccount :: Text -> Either SacctError (JobNumber, JobAccount)
    lineAccount line = first (SacctUnreadable line) (parseOnly (jobAccount <* endOfInput) line)

    jobAccount :: Parser (JobNumber, JobAccount)
    jobAccount = do
      number <- field <* char '|'
      code <- takeWhile1 (\c -> isAsciiUpper c || c == '_')
      -- A cancelled job's state goes on to say who cancelled it.
      skipWhile (/= '|')
      state <- maybe (fail ("unknown job state " <> T.unpack code)) pure (jobState code)
      elapsed <- fromInteger <$> (char '|' *> decimal) <* char '|'
      partition <- Attoparsec.takeWhile (/= '|') <* char '|'
      requested <- Attoparsec.takeWhile (/= '|') <* char '|'
      allocated <- Attoparsec.takeText
      billing <- billingEntry (if T.null allocated then requested else allocated)
      let account = MkJobAccount
            { state = state, elapsed = elapsed, billing = billing, partition = partition }
      pure (MkJobNumber number, account)

    field :: Parser Text
    field = takeWhile1 (\c -> c /= '|' && not (isEndOfLine c))

    -- The @billing@ entry of a list such as @billing=2,cpu=2,mem=5000M,node=1@.
    billingEntry :: Text -> Parser Integer
    billingEntry resources =
      case [ count | Just count <- map (T.stripPrefix "billing=") (T.splitOn "," resources) ] of
        [count] | Right n <- parseOnly (decimal <* endOfInput) count -> pure n
        _ -> fail ("no billing figure in " <> show resources)

    jobState :: Text -> Maybe JobState
    jobState code
      | code `elem` notEnded = Just NotEnded
      | code `elem` ended    = Just (Ended code)
      | otherwise            = Nothing

    -- The fifteen states of @man sacct@, \"JOB STATE CODES\" (Slurm 23.11).
    notEnded, ended :: [Text]
    notEnded = ["PENDING", "RUNNING", "SUSPENDED", "REQUEUED", "RESIZING"]
    ended =
      [ "COMPLETED", "FAILED", "TIMEOUT", "CANCELLED", "NODE_FAIL", "PREEMPTED"
      , "OUT_OF_MEMORY", "BOOT_FAIL", "DEADLINE", "REVOKED"
      ]
