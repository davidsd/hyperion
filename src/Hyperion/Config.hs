{-# LANGUAGE OverloadedStrings #-}

module Hyperion.Config where

import Data.Time.Clock         (NominalDiffTime)
import Data.Time.Format        (defaultTimeLocale, formatTime)
import Data.Time.LocalTime     (getZonedTime)
import Hyperion.CommandLine    (CommandLine)
import Hyperion.Log            qualified as Log
import Hyperion.OsPath         (OsPath, takeBaseName, takeDirectory, (<.>),
                                (</>))
import Hyperion.OsString       (OsString, fromString)
import Hyperion.ProgramId
import Hyperion.Remote         (HostNameStrategy, defaultHostNameStrategy)
import Hyperion.Slurm          qualified as Slurm
import Hyperion.Util           (Attempts (..), ConnectionAttempts (..))
import Hyperion.WorkerCpuPool  (CommandTransport, defaultCommandTransport)
import System.Directory.OsPath (copyFile, createDirectoryIfMissing)

-- | Global configuration
data HyperionConfig = HyperionConfig
  { -- | Default options to use for @sbatch@ submissions
    defaultSbatchOptions :: Slurm.SbatchOptions
  , -- | Maximum number of jobs to submit at a time
    maxSlurmJobs         :: Maybe Int
    -- | Base directory for working dirs produced by 'withWorkDir'
  , dataDir              :: OsPath
    -- | Base directory for all the log files
  , logDir               :: OsPath
    -- | Base directory for databases
  , databaseDir          :: OsPath
    -- | Base directory for copies of the main executable
  , execDir              :: OsPath
    -- | Base directory for SLURM job files
  , jobDir               :: OsPath
    -- | The command to run the main executable. Automatic if 'Nothing' (see 'newClusterEnv')
  , hyperionCommand      :: Maybe OsPath
    -- | The database from which to initiate the program database
  , initialDatabase      :: Maybe OsPath
    -- | Email address for cluster notifications from
    -- hyperion. Nothing means no emails will be sent. Note that this
    -- setting can be different from the one in defaultSbatchOptions,
    -- which controls notifications from SLURM.
  , emailAddr            :: Maybe OsString
  }

-- | Global static (compile-time) configuration. This is directly accessible to the master and to the workers
data HyperionStaticConfig = HyperionStaticConfig
  {
    -- | How commands are run on the other nodes of a job. Usually 'defaultCommandTransport'
    -- will do.
    commandTransport       :: CommandTransport
    -- | The strategy for selecting our hostname. See 'HostNameStrategy' for details.
  , hostNameStrategy       :: HostNameStrategy
    -- | How a job connects to the worker it starts on each of its other nodes, which
    -- launches all further workers there.
  , nodeLauncherConnection :: ConnectionAttempts
    -- | A program that starts every worker: the worker's own command is
    -- added to its arguments. For example @numactl --interleave=all@
    -- spreads the memory of each worker evenly over the NUMA nodes of its
    -- machine. It applies to every hyperion process that hyperion starts:
    -- the process of a Slurm job, the node launchers, and the workers
    -- they start. 'Nothing' runs the hyperion executable itself.
  , workerWrapper          :: Maybe CommandLine
  }

-- | How long a worker started on a node of a running job may take to
-- connect. It waits in no queue, so one that takes longer is lost, and
-- without a limit the job would wait for it until its own end. A program
-- on a slow file system can take minutes to load.
timeForJobWorkerToConnect :: NominalDiffTime
timeForJobWorkerToConnect = 5 * 60

-- | Default configuration, with all paths built form a single
-- 'baseDirectory'
defaultHyperionConfig :: OsPath -> HyperionConfig
defaultHyperionConfig baseDirectory = HyperionConfig
  { defaultSbatchOptions = Slurm.defaultSbatchOptions
  , maxSlurmJobs         = Nothing
  , dataDir              = baseDirectory </> "data"
  , logDir               = baseDirectory </> "logs"
  , databaseDir          = baseDirectory </> "databases"
  , execDir              = baseDirectory </> "executables"
  , jobDir               = baseDirectory </> "jobs"
  , hyperionCommand      = Nothing
  , initialDatabase      = Nothing
  , emailAddr            = Nothing
  }

defaultHyperionStaticConfig :: HyperionStaticConfig
defaultHyperionStaticConfig = HyperionStaticConfig
  { commandTransport           = defaultCommandTransport
  , hostNameStrategy           = defaultHostNameStrategy
  , nodeLauncherConnection     = MkConnectionAttempts
      { timeout = timeForJobWorkerToConnect, attempts = AtMost 1 }
  , workerWrapper              = Nothing
  }


-- | Makes the directory for a program's new database, copies the initial database there if
-- one is given, and returns the path of the new database. Without an initial database the
-- file is not created here: SQLite does that when it is first opened.
--
-- If 'ProgramId' id is @XXXXX@ and initial database filename is @original.sqlite@,
-- then the new filename is @original-XXXXX.sqlite@. If initial database path is
-- 'Nothing', then the filename is @XXXXX.sqlite@.
--
-- The path is in subdirectory @YYYY-mm@ (determined by current date) of the given base
-- directory.
prepareDatabase :: Maybe OsPath -> OsPath -> ProgramId -> IO OsPath
prepareDatabase mOldDb baseDir progId = do
  let base = case mOldDb of
        Nothing -> ""
        Just f  -> takeBaseName f <> "-"
  date <- formatTime defaultTimeLocale "%Y-%m" <$> getZonedTime
  let newDb = baseDir </> fromString date </> (base <> programIdToOsString progId) <.> "sqlite"
  createDirectoryIfMissing True (takeDirectory newDb)
  case mOldDb of
    Nothing -> return ()
    Just f -> do
      Log.info "Copying database" (f, newDb)
      copyFile f newDb
  return newDb

-- | Given base directory and 'ProgramId' (@==XXXXX@), returns the @YYYY-mm/XXXXX@
-- subdirectory of the base directory (determined by current date).
datedProgramDir :: OsPath -> ProgramId -> IO OsPath
datedProgramDir baseDir progId = do
  date <- formatTime defaultTimeLocale "%Y-%m" <$> getZonedTime
  return $ baseDir </> fromString date </> programIdToOsString progId
