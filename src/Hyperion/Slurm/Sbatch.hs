{-# LANGUAGE ApplicativeDo       #-}
{-# LANGUAGE DeriveAnyClass      #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE RecordWildCards     #-}
{-# LANGUAGE TypeApplications    #-}

module Hyperion.Slurm.Sbatch where

import Control.Applicative     (optional)
import Control.Exception       (IOException, tryJust)
import Control.Monad.Catch     (Exception)
import Data.Attoparsec.Text    (char, decimal, endOfInput, parseOnly, sepBy1,
                                takeWhile1)
import Data.Attoparsec.Text    qualified as Attoparsec
import Data.Char               (isSpace)
import Data.List               (isPrefixOf)
import Data.Maybe              (catMaybes)
import Data.Text               qualified as T
import Data.Time.Clock         (NominalDiffTime)
import Hyperion.Log            qualified as Log
import Hyperion.OsPath         (OsPath, takeDirectory)
import Hyperion.OsString       (OsString, fromString, showOs, toString)
import Hyperion.Slurm.JobId    (JobNumber (..))
import Hyperion.Util           (day, hour, minute, shellEsc)
import Options.Applicative     (ReadM, auto, eitherReader, help, long, metavar,
                                option, short, strOption, value)
import Options.Applicative     qualified as Applicative
import System.Directory.OsPath (createDirectoryIfMissing)
import System.Environment      (getEnvironment)
import System.Exit             (ExitCode (..))
import System.IO.Error         (isDoesNotExistError, isPermissionError)
import System.Process          (CreateProcess (env), proc,
                                readCreateProcessWithExitCode)

-- | Error from running @sbatch@.
data SbatchError = SbatchError
  { -- | 'Left' if @sbatch@ could not be started (it is not on @PATH@ or not
    -- executable); otherwise its exit code and the contents of its stdout
    -- and stderr.
    result :: Either IOException (ExitCode, OsString, OsString)
    -- | The @sbatch@ command line, then the script for its stdin
  , input  :: OsString
  } deriving (Show, Exception)

-- | Type representing possible options for @sbatch@. Map 1-to-1 to @sbatch@
-- options, so see @man sbatch@ for details.
data SbatchOptions = SbatchOptions
  {
  -- | Job name (\"--job-name\"). For the jobs that hyperion names itself
  -- (see 'Hyperion.Cluster.slurmWorkerLauncher') this is the start of the
  -- name.
    jobName        :: Maybe OsString
  -- | Working directory for the job (\"--D\")
  , chdir          :: Maybe OsPath
  -- | Where to direct 'stdout' of the job (\"--output\")
  , output         :: Maybe OsPath
  -- | Number of nodes (\"--nodes\")
  , nodes          :: Int
  -- | Number of tasks per node (\"--ntasks-per-node\")
  , nTasksPerNode  :: Int
  -- | Job time limit (\"--time\")
  , time           :: NominalDiffTime
  -- | Memory per node, use suffix K,M,G, or T to define the units. (\"--mem\")
  , mem            :: Maybe OsString
  -- | (\"--mail-type\")
  , mailType       :: Maybe OsString
  -- | (\"--mail-user\")
  , mailUser       :: Maybe OsString
  -- | @SLURM@ partition (\"--partition\")
  , partition      :: Maybe OsString
  -- | (\"--constraint")
  , constraint     :: Maybe OsString
  -- | (\"--account")
  , account        :: Maybe OsString
  -- | (\"--qos")
  , qos            :: Maybe OsString
  -- | Nodes that the job must not get (\"--exclude")
  , exclude        :: Maybe OsString
  -- | Shell code put, as is, in the sbatch script before the command.
  -- Separate several commands with newlines or @;@.
  , scriptPreamble :: Maybe OsString
  } deriving (Show)

-- | Default 'SbatchOptions'. Request 1 task on 1 node for 24 hrs, everything else
-- unspecified.
defaultSbatchOptions :: SbatchOptions
defaultSbatchOptions = SbatchOptions
  { jobName         = Nothing
  , chdir           = Nothing
  , output          = Nothing
  , nodes           = 1
  , nTasksPerNode   = 1
  , time            = 24*hour
  , mem             = Nothing
  , mailType        = Nothing
  , mailUser        = Nothing
  , partition       = Nothing
  , constraint      = Nothing
  , account         = Nothing
  , qos             = Nothing
  , exclude         = Nothing
  , scriptPreamble   = Nothing
  }

-- | Convert 'SbatchOptions' to command-line arguments for @sbatch@
sBatchOptionArgs :: SbatchOptions -> [OsString]
sBatchOptionArgs opts =
  concat [ [opt, val] | (opt, Just val) <- optPairs ]
  -- A job that Slurm puts back in the queue starts a worker that its
  -- master no longer waits for, and the budget cannot follow it.
  ++ ["--no-requeue"]
  where
    optPairs =
      [ ("--job-name",        opts.jobName)
      -- sbatch changed this option from workdir to chdir
      -- at some point, so we need to use the short name
      , ("-D",                opts.chdir)
      , ("--output",          opts.output)
      , ("--nodes",           Just (showOs opts.nodes))
      , ("--ntasks-per-node", Just (showOs opts.nTasksPerNode))
      , ("--time",            Just (formatRuntime opts.time))
      , ("--mem",             opts.mem)
      , ("--mail-type",       opts.mailType)
      , ("--mail-user",       opts.mailUser)
      , ("--partition",       opts.partition)
      , ("--constraint",      opts.constraint)
      , ("--account",         opts.account)
      , ("--qos",             opts.qos)
      , ("--exclude",         opts.exclude)
      ]

-- | Parse command-line options for sbatch, see https://slurm.schedmd.com/sbatch.html#SECTION_OPTIONS
--
-- NB: string options use 'strOption' so that they accept the value @sbatch@
-- itself accepts (@--mem 64G@). Do not use @option auto@ here: that parses via
-- 'Read', which requires the value to be quoted as a Haskell string literal
-- (@--mem '"64G"'@).
sBatchOptionsParser :: Applicative.Parser SbatchOptions
sBatchOptionsParser = do
  jobName <- optional $ strOption $ short 'J' <> long "job-name" <> metavar "STRING"
  chdir <- optional $ strOption $ short 'D' <> long "chdir" <> metavar "PATH"
  output <- optional $ strOption $ short 'o' <> long "output" <> metavar "PATH"
  nodes <- option auto $ short 'N' <> long "nodes" <> value defaultSbatchOptions.nodes <> metavar "INT"
  nTasksPerNode <-option auto $ long "ntasks-per-node" <> value defaultSbatchOptions.nTasksPerNode <> metavar "INT"
  time <- option readTime $ short 't' <> long "time" <> value defaultSbatchOptions.time <> metavar "TIME"
  mem <- optional $ strOption $ long "mem" <> metavar "STRING"
  mailType <- optional $ strOption $ long "mail-type" <> metavar "STRING"
  mailUser <- optional $ strOption $ long "mail-user" <> metavar "STRING"
  partition <- optional $ strOption $ short 'p' <> long "partition" <> metavar "STRING"
  constraint <- optional $ strOption $ short 'C' <> long "constraint" <> metavar "STRING"
  account <- optional $ strOption $ short 'A' <> long "account" <> metavar "STRING"
  qos <- optional $ strOption $ short 'q' <> long "qos" <> metavar "STRING"
  exclude <- optional $ strOption $ short 'x' <> long "exclude" <> metavar "STRING"
  scriptPreamble <- optional $ strOption $ long "script-preamble" <> metavar "STRING"
    <> help "Shell code to run in the batch script before the command, as is; \
            \separate several commands with ';' (e.g. 'module load gcc; module load openmpi')"
  pure SbatchOptions {..}
  where
    readTime :: ReadM NominalDiffTime
    readTime = eitherReader $ parseOnly (slurmTimeParser <* endOfInput) . T.pack

    slurmTimeParser :: Attoparsec.Parser NominalDiffTime
    slurmTimeParser = do
      dd :: Maybe Integer <- optional $ decimal <* char '-'
      hmsList :: [Integer] <- decimal `sepBy1` char ':'
      dhms <- case (dd, hmsList) of
        (Nothing, [m])       -> pure [0, 0, m, 0]
        (Nothing, [m, s])    -> pure [0, 0, m, s]
        (Nothing, [h, m, s]) -> pure [0, h, m, s]
        (Just d, [h])        -> pure [d, h, 0, 0]
        (Just d, [h, m])     -> pure [d, h, m, 0]
        (Just d, [h, m, s])  -> pure [d, h, m, s]
        _                    -> fail "invalid SLURM time format"
      pure $ sum $
        zipWith (*)
        (fromIntegral <$> dhms)
        [day, hour, minute, 1]

sbatchOutputParser :: Attoparsec.Parser JobNumber
sbatchOutputParser = MkJobNumber <$> ("Submitted batch job " *> takeWhile1 (not . isSpace) <* "\n")

-- | Runs @sbatch@ on a batch file with options pulled from 'SbatchOptions' and
-- script given as the 'OsPath' input parameter. @sbatch@ runs without a shell
-- and reads the script, as is, from stdin. If @sbatch@ cannot be started or
-- fails then throws 'SbatchError'.
--
-- The caller may itself run in a Slurm job. sbatch would pass on that job's
-- @SLURM_@ variables, and @srun@ in the new job obeys some of them: with
-- @SLURM_CPU_BIND@ every process would be put on the caller's CPUs. So sbatch
-- is started without them, but for the one that says where Slurm's
-- configuration is.
sbatchScript :: SbatchOptions -> OsPath -> IO JobNumber
sbatchScript opts script = do
  mapM_ (createDirectoryIfMissing True) $
    catMaybes [ chdir opts
              , fmap takeDirectory opts.output
              ]
  environment <- filter (not . ofCallersJob . fst) <$> getEnvironment
  outcome <- tryJust startFailure $
    readCreateProcessWithExitCode
      (proc "sbatch" (map toString sbatchArgs)) { env = Just environment }
      (toString wrappedScript)
  case outcome of
    Left e -> Log.throw (SbatchError (Left e) input)
    Right (exit, out, err) -> case (exit, parseOnly sbatchOutputParser (T.pack out)) of
      (ExitSuccess, Right j) -> return j
      _                      -> Log.throw (SbatchError (Right (exit, fromString out, fromString err)) input)
  where
    sbatchArgs = sBatchOptionArgs opts
    ofCallersJob name = "SLURM_" `isPrefixOf` name && name /= "SLURM_CONF"
    input = shellEsc "sbatch" sbatchArgs <> "\n" <> wrappedScript
    -- Other IO errors can come after sbatch has submitted the job, so
    -- retrying on them could submit it twice.
    startFailure e
      | isDoesNotExistError e || isPermissionError e = Just e
      | otherwise                                    = Nothing
    preamble = case opts.scriptPreamble of
      Just t  -> t <> "\n"
      Nothing -> ""
    wrappedScript = "#!/bin/sh\n" <> preamble <> script

-- | Formats 'NominalDiffTime' into @hh:mm:ss@.
formatRuntime :: NominalDiffTime -> OsString
formatRuntime t = padNum h <> ":" <> padNum m <> ":" <> padNum s
  where
    h = quotBy 3600 t
    m = remBy 60 (quotBy 60 t)
    s = remBy 60 (quotBy 1 t)

    padNum x = fromString $ case length (show x) of
      1 -> '0' : show x
      _ -> show x

    quotBy :: Real t => t -> t -> Integer
    quotBy d n = truncate (toRational n / toRational d)

    remBy :: Real t => t -> t -> t
    remBy d n = n - (fromInteger f) * d where
      f = quotBy d n

-- | Runs the command given by 'OsPath' with arguments @['OsString']@ in
-- @sbatch@ script via 'sbatchScript'. The command is a single program, not
-- shell code, and the arguments reach it as they are: the shell expands
-- nothing in them. If 'sbatch' fails then throws 'SbatchError'.
sbatchCommand :: SbatchOptions -> OsPath -> [OsString] -> IO JobNumber
sbatchCommand opts cmd args = sbatchScript opts (shellEsc cmd args)
