{-# LANGUAGE DeriveAnyClass     #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE LambdaCase         #-}
{-# LANGUAGE NoFieldSelectors   #-}
{-# LANGUAGE StrictData         #-}

-- | Cancelling a Slurm job (@scancel@).
module Hyperion.Slurm.Scancel
  ( scancel
  , ScancelError (..)
  ) where

import Control.Exception      (Exception, throwIO)
import Data.Text              qualified as T
import Hyperion.Slurm.Command (CommandFailure, runSlurmCommand)
import Hyperion.Slurm.JobId   (JobNumber, jobNumberText)

-- | @scancel@ could not be run, failed, or did not end.
data ScancelError = MkScancelError
  { job     :: JobNumber
  , failure :: CommandFailure
  } deriving stock (Show)
    deriving anyclass (Exception)

-- | Cancels the given job, pending or running. A job that has already
-- ended is not an error. Throws 'ScancelError'.
scancel :: JobNumber -> IO ()
scancel job = runSlurmCommand "scancel" [T.unpack (jobNumberText job)] >>= \case
  Right _      -> pure ()
  Left failure -> throwIO (MkScancelError { job = job, failure = failure })
