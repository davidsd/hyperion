{-# LANGUAGE ApplicativeDo       #-}
{-# LANGUAGE DerivingStrategies  #-}
{-# LANGUAGE NoFieldSelectors    #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings   #-}

-- | The command that starts a worker process: how the master writes it, and how the
-- worker reads its arguments.
module Hyperion.WorkerCommand
  ( WorkerArguments (..)
  , workerOpts
  , debugLogArg
  , hyperionWorkerCommand
  ) where

import Hyperion.CommandLine (CommandLine (..))
import Hyperion.Log         qualified as Log
import Hyperion.OsPath      (OsPath)
import Hyperion.OsString    (OsString, fromString, toString)
import Hyperion.Worker      (Service, decodeService, encodeService)
import Options.Applicative  (Parser, ReadM, eitherReader, flag, help, long,
                             metavar, option, strOption)

-- Note: The argument list in hyperionWorkerCommand and the workerOpts
-- parser must be kept in sync; test/Main.hs checks this.

-- | What the master tells a worker process on its command line.
data WorkerArguments = MkWorkerArguments
  { -- | On the master, for the worker to connect to.
    service      :: Service
  , logFile      :: OsPath
    -- | The lowest level that the worker logs, usually that of the master
    -- ('Log.getThreshold').
  , logThreshold :: Log.Level
  } deriving stock (Eq, Show)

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
workerOpts :: Parser WorkerArguments
workerOpts = do
  service <- option serviceReader
    (long (toString serviceArg)
      <> metavar "SERVICE"
      <> help "Service on master process (binary encoded)")
  logFile <- strOption
    (long (toString logFileArg)
      <> metavar "PATH"
      <> help "Path for worker log file")
  logThreshold <- flag Log.Info Log.Debug
    (long (toString debugLogArg)
      <> help "Also log what is only of use when looking for a fault")
  pure MkWorkerArguments
    { service = service, logFile = logFile, logThreshold = logThreshold }

-- | The command that starts the given hyperion executable as a worker. It is the same on
-- every way to the worker's node: by @sbatch@, by the
-- 'Hyperion.WorkerCpuPool.CommandTransport', or by a hyperion process already there. With
-- a wrapper (the @workerWrapper@ of a 'Hyperion.Config.HyperionStaticConfig') the
-- wrapper is run, and the worker's command follows its arguments.
--
-- NB: if it is called directly from the same executable on the same machine,
-- then MaxRSS for the worker will be wrong (inherited from parent).
-- See https://github.com/davidsd/hyperion/issues/3
hyperionWorkerCommand :: Maybe CommandLine -> OsPath -> WorkerArguments -> CommandLine
hyperionWorkerCommand maybeWrapper hyperionExecutable worker = case maybeWrapper of
  Nothing      -> MkCommandLine { executable = hyperionExecutable, arguments = workerArguments }
  Just wrapper -> wrapper
    { arguments = wrapper.arguments ++ hyperionExecutable : workerArguments }
  where
    workerArguments =
      [ "worker"
      , "--" <> serviceArg, encodeService worker.service
      , "--" <> logFileArg, worker.logFile
      ] ++ [ "--" <> debugLogArg | worker.logThreshold == Log.Debug ]
