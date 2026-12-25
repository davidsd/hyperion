{-# LANGUAGE ApplicativeDo         #-}
{-# LANGUAGE DerivingStrategies    #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase            #-}
{-# LANGUAGE NoFieldSelectors      #-}
{-# LANGUAGE OverloadedRecordDot   #-}
{-# LANGUAGE OverloadedStrings     #-}

-- | The main function of an executable that holds a list of programs.
module Hyperion.ClusterProgram.Main
  ( clusterProgramsMain
  ) where

import Control.Exception       (evaluate)
import Control.Monad           (unless)
import Control.Monad.IO.Class  (liftIO)
import Control.Monad.Reader    (asks)
import Data.Aeson              (object)
import Data.ByteString.Lazy    qualified as ByteString.Lazy
import Data.List.NonEmpty      qualified as NonEmpty
import Data.Map.Strict         (Map)
import Data.Map.Strict         qualified as Map
import Data.Text               (Text)
import Data.Text               qualified as Text
import Data.Text.IO            qualified as Text
import Data.Time.Clock         (getCurrentTime)
import Hyperion.Cluster        (Cluster, ClusterEnv (..), ProgramInfo (..))
import Hyperion.ClusterProgram (ClusterProgram (..), DuplicateNames (..),
                                UnknownProgram (..), findProgram, indexByName)
import Hyperion.Config         (HyperionConfig (..), HyperionStaticConfig)
import Hyperion.Database       qualified as DB
import Hyperion.Main           (HyperionOpts (..), hyperionOpts, runHyperion,
                                withUtf8)
import Hyperion.OsPath         (OsPath, (</>))
import Hyperion.Program        (findMissingPrograms)
import Hyperion.RunRecord      (Installation (..), RunRecord (..),
                                encodeForReading, getCost, getInstalledPrograms,
                                programDescription, withRunRecord)
import Hyperion.Slurm.Budget   (Budget, budgetLimit, inCoreHours, limitAmount)
import Options.Applicative
import System.Directory.OsPath (makeAbsolute)
import System.Exit             (die)

-- | The options of a master, beside those of every hyperion program.
data RunOptions = MkRunOptions
  { program   :: ClusterProgram
    -- | The database of the run to continue from.
  , continues :: Maybe OsPath
  , reason    :: Maybe Text
  } deriving stock (Show)

data ProgramsCommand
  = RunHyperion (HyperionOpts RunOptions)
  | List
  | Describe ClusterProgram

-- | The main function of an executable with the given programs. Its commands:
--
--  * @master -p NAME@ runs a program and keeps a record of the run (see
--    "Hyperion.RunRecord") in the program's data directory
--  * @list@ prints the names and descriptions of the programs
--  * @show NAME@ prints the settings of a program, and what it would run with
--  * @worker@ is for hyperion itself
--
-- Two programs with one name, a name that no program has, or an external program that
-- cannot be started end the executable with an error before anything is made or submitted.
clusterProgramsMain
  :: HyperionConfig -> HyperionStaticConfig -> Installation -> [ClusterProgram] -> IO ()
clusterProgramsMain hyperionConfig staticConfig installation programList = withUtf8 $ do
  programs <- either (die . duplicatesMessage) pure (indexByName programList)
  execParser (commandInfo programs) >>= \case
    List             -> mapM_ Text.putStrLn (listLines (Map.elems programs))
    Describe program -> describe program
    RunHyperion opts -> do
      case opts of
        HyperionMaster {} -> requireExternalPrograms
        HyperionWorker _  -> pure ()
      runHyperion toConfig staticConfig (runRecorded installation) opts
  where
    toConfig options = hyperionConfig { initialDatabase = options.continues }
    describe program = do
      installedPrograms <- getInstalledPrograms installation
      ByteString.Lazy.putStr $ encodeForReading $ object $
        programDescription program installation.code installedPrograms
    -- Only in the master: a worker that ended here could not tell its master why.
    requireExternalPrograms = do
      missing <- findMissingPrograms (Map.elems installation.externalPrograms)
      unless (null missing) $ die $
        "The site's configuration names programs that cannot be run: " <> show missing
    duplicatesMessage (MkDuplicateNames names) =
      "More than one program is named " <>
      Text.unpack (Text.intercalate ", " (NonEmpty.toList names))

-- | Runs the program with a record of the run.
runRecorded :: Installation -> Budget -> RunOptions -> Cluster ()
runRecorded installation budget options = do
  programInfo <- asks (.clusterProgramInfo)
  record <- liftIO $ do
    code <- evaluate installation.code
    installedPrograms <- getInstalledPrograms installation
    -- The record is kept and read elsewhere, where a relative path would say nothing.
    continues <- traverse makeAbsolute options.continues
    start <- getCurrentTime
    pure MkRunRecord
      { programInfo       = programInfo
      , program           = options.program
      , reason            = options.reason
      , continues         = continues
      , code              = code
      , installedPrograms = installedPrograms
      , coreHoursBudget   = inCoreHours (limitAmount (budgetLimit budget))
      , start             = start
      , ending            = Nothing
      }
  withRunRecord (programInfo.programDataDir </> "run-record.json") (getCost budget) record $ do
    DB.insert (DB.KeyValMap "programName") options.program.name ()
    options.program.run

commandInfo :: Map Text ClusterProgram -> ParserInfo ProgramsCommand
commandInfo programs = info (helper <*> commands) fullDesc
  where
    commands = RunHyperion <$> hyperionOpts (runOptions programs) <|> subparser (mconcat
      [ command "list" $ info (helper <*> pure List) $
        progDesc "Print the names and descriptions of all programs"
      , command "show" $ info (helper <*> (Describe <$> argument program (metavar "NAME"))) $
        progDesc "Print the settings of a program, and the code, site and external programs \
                 \it would run with, without starting it"
      ])
    program = programReader programs

runOptions :: Map Text ClusterProgram -> Parser RunOptions
runOptions programs = do
  program <- option (programReader programs) $
    long "program" <> short 'p' <> metavar "NAME"
    <> help "Program to run. The command `list' prints the names."
  continues <- optional $ strOption $
    long "initial-database" <> short 'd' <> metavar "PATH"
    <> help "Path to initial sqlite database (optional). Will be copied and added to."
  reason <- optional $ strOption $
    long "reason" <> metavar "TEXT"
    <> help "Why the program is run, for the record of the run (optional)"
  pure MkRunOptions { program = program, continues = continues, reason = reason }

programReader :: Map Text ClusterProgram -> ReadM ClusterProgram
programReader programs = eitherReader $ \name -> case findProgram programs (Text.pack name) of
  Right program -> Right program
  Left unknown  -> Left $ Text.unpack $ Text.unlines $
    ("there is no program `" <> unknown.name <> "'. Similar names:")
    : map ("  " <>) unknown.similarNames

-- | One line for each program, with the descriptions below each other.
listLines :: [ClusterProgram] -> [Text]
listLines programs =
  [ Text.stripEnd (Text.justifyLeft width ' ' program.name <> "  " <> program.description)
  | program <- programs ]
  where
    width = maximum (0 : map (Text.length . (.name)) programs)
