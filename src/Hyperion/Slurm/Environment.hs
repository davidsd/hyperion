{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase            #-}
{-# LANGUAGE NoFieldSelectors      #-}

module Hyperion.Slurm.Environment where

import Control.Applicative           ((<|>))
import Control.Exception             (throwIO)
import Control.Monad.Trans.Maybe     (MaybeT (..), runMaybeT)
import Data.Maybe                    (fromMaybe)
import Data.Time.Clock               (UTCTime)
import Data.Time.Clock.POSIX         (posixSecondsToUTCTime)
import Hyperion.OsString             (OsString, fromString)
import Hyperion.Slurm.BillingWeights (ScontrolError (..))
import Hyperion.Slurm.Command        (runSlurmCommand)
import System.Environment            (getEnv, lookupEnv)
import Text.Read                     (readMaybe)

-- | Returns number of tasks per node by reading system environment variables.
-- If @SLURM_NTASKS_PER_NODE@ is defined, returns it. Otherwise, tries to compute
-- from @SLURM_NTASKS@ and @SLURM_JOB_NUM_NODES@. If this doens't work either,
-- fails with 'error'.
getNTasksPerNode :: IO Int
getNTasksPerNode =
  fromMaybe (error "Could not determine NTASKS_PER_NODE") <$>
  runMaybeT (lookupNTasks <|> computeNTasks)
  where
    lookupInt :: String -> MaybeT IO Int
    lookupInt name = MaybeT $ do
      mStr <- lookupEnv name
      return $ mStr >>= readMaybe @Int
    lookupNTasks = lookupInt "SLURM_NTASKS_PER_NODE"
    computeNTasks = do
      nTasks <- lookupInt "SLURM_NTASKS"
      nNodes <- lookupInt "SLURM_JOB_NUM_NODES"
      return (nTasks `div` nNodes)

-- | Returns the contents of @SLURM_JOB_NODELIST@ as a list of node names. Throws
-- 'ScontrolError' if @scontrol@, which expands the list, gives no answer.
getJobNodes :: IO [OsString]
getJobNodes = do
  nodeList <- getEnv "SLURM_JOB_NODELIST"
  runSlurmCommand "scontrol" ["show", "hostnames", nodeList] >>= \case
    Left failure -> throwIO (ScontrolFailed failure)
    Right out    -> pure (map fromString (lines out))

-- | Returns the value of @SLURMD_NODENAME@
lookupHeadNode :: IO (Maybe OsString)
lookupHeadNode = do
  node <- lookupEnv "SLURMD_NODENAME"
  pure $ fromString <$> node

-- | When a Slurm job started, and when Slurm ends it at the latest: at its
-- time limit.
data JobPeriod = MkJobPeriod
  { start :: UTCTime
  , end   :: UTCTime
  } deriving (Eq, Show)

-- | The 'JobPeriod' of the Slurm job this process runs in: 'Nothing' outside
-- a Slurm job, and in one whose Slurm does not say.
lookupJobPeriod :: IO (Maybe JobPeriod)
lookupJobPeriod =
  jobPeriodFrom <$> lookupEnv "SLURM_JOB_START_TIME" <*> lookupEnv "SLURM_JOB_END_TIME"

-- | The 'JobPeriod' from the values of @SLURM_JOB_START_TIME@ and
-- @SLURM_JOB_END_TIME@, which are seconds since the epoch. On Expanse (Slurm
-- 23.02) the end was seen to be the start plus the time limit in a job of
-- its shared partition and in one of its preempt partition; a job that Slurm
-- puts back in the queue was not looked at.
jobPeriodFrom :: Maybe String -> Maybe String -> Maybe JobPeriod
jobPeriodFrom startSeconds endSeconds =
  MkJobPeriod <$> (startSeconds >>= time) <*> (endSeconds >>= time)
  where
    time :: String -> Maybe UTCTime
    time = fmap (posixSecondsToUTCTime . fromInteger) . readMaybe
