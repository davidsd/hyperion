{-# LANGUAGE DeriveAnyClass     #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE NoFieldSelectors   #-}
{-# LANGUAGE StrictData         #-}

module Hyperion.Slurm.JobNodes
  ( JobNodes (..)
  ) where

import Data.Aeson   (FromJSON, ToJSON)
import Data.Binary  (Binary)
import GHC.Generics (Generic)

-- | The nodes that a Slurm job asks for.
data JobNodes = MkJobNodes
  { nodes        :: Int
    -- | Usually one task for each CPU of a node that the job is to use.
  , tasksPerNode :: Int
  }
  deriving stock (Eq, Ord, Show, Generic)
  deriving anyclass (Binary, FromJSON, ToJSON)
