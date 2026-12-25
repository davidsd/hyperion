{-# LANGUAGE ApplicativeDo     #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards   #-}

module Hyperion.Command where

import Hyperion.Log        qualified as Log
import Hyperion.OsPath     (OsPath)
import Hyperion.OsString   (OsString, fromString, toString)
import Hyperion.Worker     (Service (..), decodeService, encodeService)
import Options.Applicative (Parser, ReadM, eitherReader, flag, help, long,
                            metavar, option, strOption)

-- Note: The argument list in hyperionWorkerCommand and the workerOpts
-- parser must be kept in sync; test/Main.hs checks this.

-- | Haskell representation of arguments passed to the worker process.
data Worker = Worker
  { workerService :: Service
  , workerLogFile :: OsPath
    -- | The lowest level that the worker logs.
  , workerLogThreshold :: Log.Level
  } deriving (Eq, Show)

serviceReader :: ReadM Service
serviceReader = eitherReader (decodeService . fromString)

serviceArg :: OsString
serviceArg = "service"

logFileArg :: OsString
logFileArg = "logFile"

-- | Also an option of the master (see 'Hyperion.Main.hyperionOpts').
debugLogArg :: OsString
debugLogArg = "debug-log"

-- | Parses worker command-line arguments. Essentially inverse to 'hyperionWorkerCommand'.
workerOpts :: Parser Worker
workerOpts = do
  workerService <- option serviceReader
    (long (toString serviceArg)
      <> metavar "SERVICE"
      <> help "Service on master process (binary encoded)")
  workerLogFile <- strOption
    (long (toString logFileArg)
      <> metavar "PATH"
      <> help "Path for worker log file")
  workerLogThreshold <- flag Log.Info Log.Debug
    (long (toString debugLogArg)
      <> help "Also log what is only of use when looking for a fault")
  return Worker{..}

-- | Returns the @(command, [arguments])@ to run the worker process
-- NB: if it is called directly from the same executable on the same machine,
-- then MaxRSS for the worker will be wrong (inherited from parent).
-- See https://github.com/davidsd/hyperion/issues/3
--
-- The first argument is the lowest level that the worker logs, usually that of this
-- process ('Log.getThreshold').
hyperionWorkerCommand :: Log.Level -> OsPath -> Service -> OsPath -> (OsString, [OsString])
hyperionWorkerCommand logThreshold hyperionExecutable service logFile =
  ( hyperionExecutable
  , [ "worker"
    , "--"<>serviceArg, encodeService service
    , "--"<>logFileArg, logFile
    ] ++ [ "--"<>debugLogArg | logThreshold == Log.Debug ]
  )
