{-# LANGUAGE DeriveAnyClass        #-}
{-# LANGUAGE DerivingStrategies    #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase            #-}
{-# LANGUAGE NoFieldSelectors      #-}
{-# LANGUAGE OverloadedRecordDot   #-}
{-# LANGUAGE OverloadedStrings     #-}

-- | The record of a run: a small JSON file that says what was run, with which code, where,
-- why, and how it ended. It is made to be kept when the run's folders are gone, and to be
-- read by people and with @grep@. No program reads it back.
--
-- It holds no environment variables, since they can be secret.
module Hyperion.RunRecord
  ( -- * The code of an executable
    Code (..)
  , BuildInfo (..)
  , Repository (..)
  , recordedCode
    -- * What an executable uses
  , Installation (..)
  , InstalledProgram (..)
  , getInstalledPrograms
    -- * The record
  , RunRecord (..)
  , Ending (..)
  , Outcome (..)
  , Cost (..)
  , getCost
  , withRunRecord
  , programDescription
  , encodeForReading
  ) where

import Control.Exception        (IOException)
import Control.Monad.Catch      (MonadCatch, SomeException (..), throwM, try)
import Control.Monad.IO.Class   (MonadIO, liftIO)
import Data.Aeson               (FromJSON, ToJSON (..), Value, object, (.=))
import Data.Aeson               qualified as Aeson
import Data.Aeson.Encode.Pretty qualified as Pretty
import Data.Aeson.Types         (Pair)
import Data.ByteString.Lazy     (ByteString)
import Data.Map.Strict          (Map)
import Data.Text                (Text)
import Data.Text                qualified as Text
import Data.Time.Clock          (UTCTime, getCurrentTime)
import Data.Typeable            (typeOf)
import GHC.Generics             (Generic)
import GHC.Stack                (HasCallStack)
import Hyperion.Cluster         (ProgramInfo (..))
import Hyperion.ClusterProgram  (ClusterProgram (..))
import Hyperion.Log             qualified as Log
import Hyperion.OsPath          (OsPath, takeDirectory, (<.>))
import Hyperion.Program         (Program (..))
import Hyperion.ProgramId       (programIdToText)
import Hyperion.Slurm.Budget    (Budget, Ledger (..), committed, inCoreHours,
                                 readLedger)
import System.Directory.OsPath  (createDirectoryIfMissing, getModificationTime,
                                 renameFile)
import System.File.OsPath       qualified as File

-- | The code that an executable was built from, as far as the executable knows it.
data Code
  = Recorded BuildInfo
  | -- | The build did not write down what it built.
    NotRecorded
  deriving stock (Eq, Show)

-- | What a build writes into the executable.
data BuildInfo = MkBuildInfo
  { -- | The name of the site whose configuration is compiled in.
    site         :: Text
    -- | Those of the packages that were built from a folder, by name.
  , repositories :: Map Text Repository
    -- | The packages that were taken from a commit of a repository elsewhere: the
    -- repository and the commit, by the name of the package.
  , dependencies :: Map Text Text
  }
  deriving stock (Eq, Show, Generic)
  deriving anyclass (FromJSON)

-- | A repository as it was when the executable was built.
data Repository = MkRepository
  { commit                 :: Text
    -- | What was not committed, new source files included, as a patch of the commit.
    -- Empty if there was nothing.
  , changes                :: Text
    -- | Files that also were not as in the commit, but which can hold what does not
    -- belong in a record.
  , changedWithoutContents :: [Text]
  }
  deriving stock (Eq, Show, Generic)
  deriving anyclass (FromJSON, ToJSON)

-- | The code described by the JSON of a 'BuildInfo', which the build has put into a
-- module of the executable. It is an error if the JSON is not that of a 'BuildInfo'.
recordedCode :: HasCallStack => Text -> Code
recordedCode json = case Aeson.eitherDecodeStrictText json of
  Right buildInfo -> Recorded buildInfo
  Left message    -> error ("recordedCode: the build wrote " <> message)

-- | What the programs of an executable use beside their settings.
data Installation = MkInstallation
  { code             :: Code
    -- | The external programs at this site, by names for people to read.
  , externalPrograms :: Map Text Program
  }

-- | An external program, without its environment variables.
data InstalledProgram = MkInstalledProgram
  { path     :: OsPath
    -- | When the file was last changed. It tells apart two builds with one path. 'Nothing'
    -- if there is no such file.
  , modified :: Maybe UTCTime
  }
  deriving stock (Eq, Show, Generic)
  deriving anyclass (ToJSON)

getInstalledPrograms :: Installation -> IO (Map Text InstalledProgram)
getInstalledPrograms installation = traverse getInstalled installation.externalPrograms
  where
    getInstalled program = do
      modified <- try (getModificationTime program.executable) >>= \case
        Right time              -> pure (Just time)
        Left (_ :: IOException) -> pure Nothing
      pure MkInstalledProgram { path = program.executable, modified = modified }

data RunRecord = MkRunRecord
  { programInfo       :: ProgramInfo
  , program           :: ClusterProgram
    -- | Why it was run, in the words of who started it.
  , reason            :: Maybe Text
    -- | The absolute path of the database of an earlier run that this one
    -- continues from.
  , continues         :: Maybe OsPath
  , code              :: Code
  , installedPrograms :: Map Text InstalledProgram
    -- | The limit on the cost of the run's jobs.
  , coreHoursBudget   :: Double
  , start             :: UTCTime
    -- | 'Nothing' while the run lasts, and for ever if it is killed.
  , ending            :: Maybe Ending
  }

data Ending = MkEnding
  { time    :: UTCTime
  , outcome :: Outcome
  , cost    :: Cost
  }

data Outcome
  = Finished
  | -- | With the type of the error. Its text is in the log: it can contain anything, such
    -- as the environment variables of a program that failed.
    Failed Text
  deriving stock (Eq, Show)

-- | What the jobs of a run cost, in core-hours.
data Cost = MkCost
  { endedJobs       :: Double
    -- | The jobs that had not ended for Slurm's accounting, counted at their time limits.
    -- The last jobs of a run often are among them.
  , otherJobsAtMost :: Double
  }

getCost :: Budget -> IO Cost
getCost budget = do
  ledger <- readLedger budget
  pure MkCost
    { endedJobs       = inCoreHours ledger.used
    , otherJobsAtMost = inCoreHours (committed ledger - ledger.used)
    }

-- | What is known of a program before it is run: its settings, and the code and external
-- programs it would run with.
programDescription :: ClusterProgram -> Code -> Map Text InstalledProgram -> [Pair]
programDescription program code installedPrograms =
  [ "program"          .= program.name
  , "description"      .= program.description
  , "settings"         .= program.settings
  , "externalPrograms" .= installedPrograms
  ] <> case code of
    Recorded buildInfo ->
      [ "site"         .= buildInfo.site
      , "code"         .= buildInfo.repositories
      , "dependencies" .= buildInfo.dependencies
      ]
    NotRecorded ->
      [ "site" .= Aeson.Null
      , "code" .= ("not recorded when the executable was built" :: Text)
      ]

-- | A run that has not ended has an @end@ that is @null@.
instance ToJSON RunRecord where
  toJSON record = object $
    programDescription record.program record.code record.installedPrograms <>
    [ "id"              .= programIdToText record.programInfo.programId
    , "reason"          .= record.reason
    , "continues"       .= record.continues
    , "database"        .= record.programInfo.programDatabase
    , "logDir"          .= record.programInfo.programLogDir
    , "coreHoursBudget" .= record.coreHoursBudget
    , "start"           .= record.start
    , "end"             .= fmap (.time) record.ending
    ] <> case record.ending of
      Nothing     -> []
      Just ending -> outcomeFields ending.outcome <>
        [ "coreHoursOfEndedJobs"       .= ending.cost.endedJobs
        , "coreHoursOfOtherJobsAtMost" .= ending.cost.otherJobsAtMost
        ]
    where
      outcomeFields = \case
        Finished         -> [ "outcome" .= ("finished" :: Text) ]
        Failed errorType -> [ "outcome" .= ("failed" :: Text), "errorType" .= errorType ]

-- | JSON over several lines, with the short fields of a record first.
encodeForReading :: Value -> ByteString
encodeForReading = Pretty.encodePretty' Pretty.defConfig
  { Pretty.confIndent          = Pretty.Spaces 2
  , Pretty.confTrailingNewline = True
  , Pretty.confCompare         = Pretty.keyOrder
      [ "id", "program", "description", "reason", "start", "end", "outcome", "errorType"
      , "coreHoursBudget", "coreHoursOfEndedJobs", "coreHoursOfOtherJobsAtMost"
      , "continues", "database", "logDir", "site", "settings", "externalPrograms", "code"
      , "dependencies"
      ] <> compare
  }

-- | Runs the action with a record of it in the given file, written before the action
-- starts and completed when it has ended, also if by an error.
--
-- It is an error if the record cannot be written at the start: nothing is computed yet, and
-- what the record says cannot be found out later. If it cannot be completed at the end,
-- that is only logged: the results are there, and so is the record from the start.
withRunRecord :: (MonadIO m, MonadCatch m) => OsPath -> IO Cost -> RunRecord -> m a -> m a
withRunRecord file getRunCost record go = do
  liftIO (writeRunRecord file record)
  Log.info "Record of this run" file
  result <- try go
  liftIO $ try (complete (either failed (const Finished) result)) >>= \case
    Right ()                -> pure ()
    Left (e :: IOException) -> Log.warn "Could not complete the record of this run" e
  either (throwM @_ @SomeException) pure result
  where
    failed (SomeException e) = Failed (Text.pack (show (typeOf e)))
    complete outcome = do
      time <- getCurrentTime
      cost <- getRunCost
      writeRunRecord file record
        { ending = Just MkEnding { time = time, outcome = outcome, cost = cost } }

-- | Writes the file so that at every moment it has a whole record or none.
writeRunRecord :: OsPath -> RunRecord -> IO ()
writeRunRecord file record = do
  createDirectoryIfMissing True (takeDirectory file)
  File.writeFile unfinished (encodeForReading (toJSON record))
  renameFile unfinished file
  where
    unfinished = file <.> "unfinished"
