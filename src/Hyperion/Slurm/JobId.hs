{-# LANGUAGE DerivingStrategies #-}

module Hyperion.Slurm.JobId where

import Data.Text (Text)

-- | How a job is identified: by its number in Slurm, or by a name.
data JobId = JobId JobNumber | JobName Text
  deriving (Show, Eq, Ord)

-- | The number that Slurm gives a job it has accepted, as @sbatch@
-- prints it. Slurm's own commands (@sacct@, @scancel@) take it.
newtype JobNumber = MkJobNumber Text
  deriving stock (Show)
  deriving newtype (Eq, Ord)

-- | The number as Slurm's commands take it.
jobNumberText :: JobNumber -> Text
jobNumberText (MkJobNumber number) = number
