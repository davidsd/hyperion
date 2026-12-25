{-# LANGUAGE DerivingStrategies    #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors      #-}
{-# LANGUAGE OverloadedRecordDot   #-}
{-# LANGUAGE OverloadedStrings     #-}

-- | Programs that an executable holds as values and starts by name. The main function of
-- such an executable is 'Hyperion.ClusterProgram.Main.clusterProgramsMain'.
module Hyperion.ClusterProgram
  ( ClusterProgram (..)
  , clusterProgram
    -- * Finding a program by its name
  , indexByName
  , DuplicateNames (..)
  , findProgram
  , UnknownProgram (..)
  ) where

import Data.Aeson                           (ToJSON (..), Value)
import Data.List                            (sortOn)
import Data.List.NonEmpty                   (NonEmpty (..))
import Data.List.NonEmpty                   qualified as NonEmpty
import Data.Map.Strict                      (Map)
import Data.Map.Strict                      qualified as Map
import Data.Text                            (Text)
import Data.Text                            qualified as Text
import Hyperion.Cluster                     (Cluster)
import Options.Applicative.Help.Levenshtein (editDistance)

-- | A computation that can be started by name.
data ClusterProgram = MkClusterProgram
  { name        :: Text
    -- | One line, for a list of programs.
  , description :: Text
    -- | What the program computes with, for people to read and for the record of a run.
  , settings    :: Value
  , run         :: Cluster ()
  }

-- | By its name. A program contains a function, which cannot be shown.
instance Show ClusterProgram where
  showsPrec _ program = shows program.name

-- | A program that runs the function on the settings. The function has no other access to
-- them, so the settings that are shown and recorded are those that are used.
clusterProgram :: ToJSON s => Text -> Text -> s -> (s -> Cluster ()) -> ClusterProgram
clusterProgram name description settings run = MkClusterProgram
  { name        = name
  , description = description
  , settings    = toJSON settings
  , run         = run settings
  }

-- | Names that more than one program has.
newtype DuplicateNames = MkDuplicateNames (NonEmpty Text)
  deriving stock (Eq, Show)

-- | The programs by their names, which must differ.
indexByName :: [ClusterProgram] -> Either DuplicateNames (Map Text ClusterProgram)
indexByName programs = case NonEmpty.nonEmpty duplicates of
  Just names -> Left (MkDuplicateNames names)
  Nothing    -> Right (Map.fromList [ (program.name, program) | program <- programs ])
  where
    duplicates = Map.keys $ Map.filter (> (1 :: Int)) $
      Map.fromListWith (+) [ (program.name, 1) | program <- programs ]

-- | A name that no program has.
data UnknownProgram = MkUnknownProgram
  { name         :: Text
    -- | Of the programs there are, the most similar one first.
  , similarNames :: [Text]
  }
  deriving stock (Eq, Show)

findProgram :: Map Text ClusterProgram -> Text -> Either UnknownProgram ClusterProgram
findProgram programs name = maybe (Left unknown) Right (Map.lookup name programs)
  where
    unknown = MkUnknownProgram
      { name = name, similarNames = take 5 (sortOn dissimilarity (Map.keys programs)) }
    -- First the names that contain the given one, which may be far from it in edits.
    dissimilarity other =
      ( not (Text.toLower name `Text.isInfixOf` Text.toLower other)
      , editDistance (Text.unpack name) (Text.unpack other)
      )
