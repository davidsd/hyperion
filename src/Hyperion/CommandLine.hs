{-# OPTIONS_GHC -fplugin=Hyperion.Static.Plugin #-}
{-# LANGUAGE DeriveAnyClass     #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE NoFieldSelectors   #-}
{-# LANGUAGE StaticPointers     #-}

module Hyperion.CommandLine
  ( CommandLine (..)
  ) where

import Data.Aeson      (FromJSON, ToJSON)
import Data.Binary     (Binary)
import GHC.Generics    (Generic)
import Hyperion.OsPath (OsPath, OsString)
import Hyperion.Static (Static)

-- | A program and what it is run with. No shell reads it, so nothing in it is quoted.
data CommandLine = MkCommandLine
  { -- | A path, or a name to look up in @PATH@.
    executable :: OsPath
  , arguments  :: [OsString]
  }
  deriving stock (Eq, Ord, Show, Generic)
  deriving anyclass (Binary, FromJSON, ToJSON, Static Binary)
