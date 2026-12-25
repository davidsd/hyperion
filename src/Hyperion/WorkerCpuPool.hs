{-# LANGUAGE DeriveAnyClass      #-}
{-# LANGUAGE DerivingStrategies  #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE TypeApplications    #-}

module Hyperion.WorkerCpuPool
  ( CommandTransport (..)
  , defaultCommandTransport
  , defaultSshCommand
  , defaultSrunCommand
  , NumCPUs
  , SSHError
  , WorkerAddr(..)
  , WorkerCpuPool(..)
  , withWorkerAddr
  , getSlurmAddrs
  , newPool
  , newPoolFromSlurmEnv
  , remoteRunCmd
  ) where

import Control.Concurrent.STM      (atomically, check)
import Control.Concurrent.STM.TVar (TVar, modifyTVar, newTVarIO, readTVar)
import Control.Exception           (Exception)
import Control.Monad               (when)
import Control.Monad.Catch         (MonadMask, bracket, try)
import Control.Monad.IO.Class      (MonadIO, liftIO)
import Data.Aeson                  (FromJSON, ToJSON)
import Data.Binary                 (Binary)
import Data.List.Extra             (maximumOn)
import Data.Map.Strict             (Map)
import Data.Map.Strict             qualified as Map
import GHC.Generics                (Generic)
import Hyperion.CommandLine        (CommandLine (..))
import Hyperion.Log                qualified as Log
import Hyperion.OsString           (OsString, fromString, toString)
import Hyperion.Slurm              qualified as Slurm
import Hyperion.Util               (Attempts (..), retryRepeated,
                                    runCmdLocalAsync, shellEsc)
import System.Exit                 (ExitCode (..))
import System.Process              (proc, readCreateProcessWithExitCode)

-- * General comments
-- $
-- This module defines 'WorkerCpuPool', a datatype that provides a mechanism
-- for @hyperion@ to manage the resources allocated to it by @SLURM@. The only
-- resource that is managed are the CPU's on the allocated nodes. This module
-- works under the assumption that the same number of CPU's has been allocated
-- on all the nodes allocated to the job.
--
-- A 'WorkerCpuPool' is essentially a 'TVar' containing the 'Map' that maps
-- node addresses to the number of CPU's available on that node. The addess can
-- be a remote node or the local node on which 'WorkerCpuPool' is hosted.
--
-- The most important function defined in this module is 'withWorkerAddr' which
-- allocates the requested number of CPUs from the pull on a single node and
-- runs a user function with the address of that node. The allocation mechanism
-- is very simple and allocates CPU's on the worker which has the most idle CPUs.
--
-- We also provide 'remoteRunCmd' for running commands on the nodes via @ssh@ or @srun@.
-- * 'WorkerCpuPool' documentation
-- $
-- | A type alias for the number of available CPUs
type NumCPUs = Int

-- | The 'WorkerCpuPool' type, contaning a map of available CPU resources
data WorkerCpuPool = WorkerCpuPool
  { cpuMap :: TVar (Map WorkerAddr NumCPUs)
  }

-- | 'newPool' creates a new 'WorkerCpuPool' from a 'Map'.
newPool :: Map WorkerAddr NumCPUs -> IO WorkerCpuPool
newPool cpus = WorkerCpuPool <$> newTVarIO cpus

-- | A 'WorkerAddr' representing a node address. Can be a remote node or the local node
data WorkerAddr
  = LocalHost OsString
  | RemoteAddr OsString
  deriving (Eq, Ord, Show, Generic, Binary, FromJSON, ToJSON)

-- | Reads the system environment to obtain the list of nodes allocated to the job.
-- If the local node is in the list, then records it too, as 'LocalHost'.
getSlurmAddrs :: IO [WorkerAddr]
getSlurmAddrs = do
  jobNodes <- Slurm.getJobNodes
  mHeadNode <- Slurm.lookupHeadNode
  return $ map (toAddr mHeadNode) jobNodes
  where
    toAddr mh n =
      if mh == Just n
        then LocalHost n
        else RemoteAddr n

-- | Reads the system environment to determine the number of CPUs available on
-- each node (the same number on each node), and creates a new 'WorkerCpuPool'
-- for the @['WorkerAddr']@ assuming that all CPUs are available.
newPoolFromSlurmEnv :: [WorkerAddr] -> IO WorkerCpuPool
newPoolFromSlurmEnv nodes = do
  when (null nodes) (Log.throwError "Empty node list")
  cpusPerNode <- Slurm.getNTasksPerNode
  newPool $ Map.fromList $ zip nodes (repeat cpusPerNode)

-- | Finds the worker with the most available CPUs and runs the given
-- routine with the address of that worker. Blocks if the number of
-- available CPUs is less than the number requested.
withWorkerAddr ::
     (MonadIO m, MonadMask m)
  => WorkerCpuPool
  -> NumCPUs
  -> (WorkerAddr -> m a)
  -> m a
withWorkerAddr pool cpus go =
  bracket (liftIO getWorkerAddr) (liftIO . replaceWorkerAddr) go
  where
    getWorkerAddr =
      atomically $ do
        workers <- readTVar pool.cpuMap
      -- find the worker with the largest number of cpus
        let (addr, availCpus) = maximumOn snd $ Map.toList workers
      -- If not enough cpus are available, retry
        check (availCpus >= cpus)
      -- subtract the requested cpus from the worker's total
        modifyTVar pool.cpuMap (Map.adjust (subtract cpus) addr)
        return addr
    replaceWorkerAddr addr =
      atomically
        $
        -- add back the requested cpus to the worker's total
         modifyTVar pool.cpuMap (Map.adjust (+ cpus) addr)

-- * 'remoteRunCmd' documentation
-- $
-- Type for @ssh@ errors. The 'String's are 'stdout' and 'stderr' of @ssh@.
data SSHError =
  SSHError OsString (ExitCode, OsString, OsString)
  deriving (Show, Exception)

-- | The command used to run processes on another node, with the options for it. With
-- @SSH MkCommandLine { executable = \"XX\", arguments = [\"-a\", \"-b\"] }@ it is
--
-- > XX -a -b <addr> <command>
--
-- where @\<addr\>@ is the remote address and @\<command\>@ is the command we need
-- to run there. With the same after 'SRun' it is
--
-- > XX -a -b --nodelist <addr> <command>
data CommandTransport
  = SSH CommandLine
  | SRun CommandLine
  deriving (Eq, Ord, Show, Generic, Binary, FromJSON, ToJSON)

-- | 'SSH' with 'defaultSshCommand'.
defaultCommandTransport :: CommandTransport
defaultCommandTransport = SSH defaultSshCommand

-- | > ssh -f -o "UserKnownHostsFile /dev/null"
--
-- The option @-o@ deals with host key verification failures. With @-f@ @ssh@ goes to
-- the background before executing the @sh@ call. This allows for a faster return from
-- 'readCreateProcessWithExitCode'.
--
-- Note that @\"UserKnownHostsFile \/dev\/null\"@ doesn't seem to work on Helios.
-- Using instead @\"StrictHostKeyChecking=no\"@ seems to work.
defaultSshCommand :: CommandLine
defaultSshCommand = MkCommandLine
  { executable = "ssh", arguments = ["-f", "-o", "UserKnownHostsFile /dev/null"] }

-- | > srun --external-launcher --nodes=1 --ntasks=1 --immediate
defaultSrunCommand :: CommandLine
defaultSrunCommand = MkCommandLine
  { executable = "srun"
  , arguments  = ["--external-launcher", "--nodes=1", "--ntasks=1", "--immediate"]
  }

-- | Runs a given command on remote host (with address given by the first 'String') with the
-- given arguments via @ssh@ using the 'CommandTransport'. Makes at most 10 attempts via 'retryRepeated'.
-- If fails, propagates 'SSHError' outside.
--
-- @ssh@ needs to be able to authenticate on the remote
-- node without a password. In practice you will probably need to set up public
-- key authentiticaion.
--
-- @ssh@ is invoked to run @sh@ that calls @nohup@ to run the supplied command
-- in background.
remoteRunCmd :: OsString -> CommandTransport -> CommandLine -> IO ()
remoteRunCmd addr (SSH ssh) command =
  retryRepeated (AtMost 10) (try @IO @SSHError) $ do
    (exit, out, err) <- readCreateProcessWithExitCode (proc (toString ssh.executable) sshArgs) ""
    case exit of
      ExitSuccess -> return ()
      _           -> Log.throw (SSHError addr (exit, fromString out, fromString err))
  where
    sshArgs = map toString $ ssh.arguments ++ [addr, shellEsc "sh" ["-c", inBackground]]
    -- NB: without /dev/null, nohup waits in some cases, e.g. for sleep 5s
    inBackground = shellEsc "nohup" (command.executable : command.arguments)
      <> " >/dev/null 2>&1 </dev/null &"
remoteRunCmd addr (SRun srun) command = runCmdLocalAsync srun
  { arguments = srun.arguments ++ ["--nodelist", addr, command.executable] ++ command.arguments }
