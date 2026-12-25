{-# LANGUAGE DeriveAnyClass     #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE LambdaCase         #-}
{-# LANGUAGE OverloadedStrings  #-}
{-# LANGUAGE StrictData         #-}

-- | What Slurm bills for one CPU in each partition of the cluster.
--
-- Slurm bills a job by a figure, @billing@, which is the number of the
-- job's CPUs unless the cluster weights it: so much for each CPU, so
-- much for each GB of memory, and so on, set for each partition
-- (@TRESBillingWeights@ in @man slurm.conf@). On such a cluster a job's
-- figure divided by the weight of one CPU in its partition is the
-- number of CPUs that the job is billed like.
module Hyperion.Slurm.BillingWeights
  ( BillingPerCpu
  , unweighted
  , billingPerCpuIn
  , readBillingPerCpu
  , parseBillingPerCpu
  , ScontrolError (..)
  ) where

import Control.Exception      (Exception, throwIO)
import Data.Attoparsec.Text   (endOfInput, parseOnly, rational)
import Data.Map.Strict        (Map)
import Data.Map.Strict        qualified as Map
import Data.Text              (Text)
import Data.Text              qualified as T
import Hyperion.Slurm.Command (CommandFailure, runSlurmCommand)

-- | For each partition that weights its billing figure, what it bills
-- for one CPU: a positive number.
newtype BillingPerCpu = MkBillingPerCpu (Map Text Rational)
  deriving stock (Eq, Show)

-- | No partition weights its billing figure.
unweighted :: BillingPerCpu
unweighted = MkBillingPerCpu Map.empty

-- | What the partition of the given name bills for one CPU. It is 1 for
-- a partition without weights, where the figure is the number of CPUs,
-- and also for one that is not known or bills nothing for a CPU: a job
-- there counts by Slurm's figure as it is.
--
-- A job that waits for the first of several partitions has them all as
-- its partition, separated by commas. It gets the smallest of their
-- weights, so that it is not counted too low.
billingPerCpuIn :: BillingPerCpu -> Text -> Rational
billingPerCpuIn (MkBillingPerCpu weights) partitions =
  minimum [ Map.findWithDefault 1 partition weights | partition <- T.splitOn "," partitions ]

data ScontrolError
  = -- | @scontrol@ could not be run, failed, or did not end.
    ScontrolFailed CommandFailure
    -- | A partition's description, as @scontrol@ printed it, cannot be
    -- read.
  | ScontrolUnreadable { line :: Text, problem :: String }
  deriving stock (Eq, Show)
  deriving anyclass (Exception)

-- | Asks Slurm for the weights of every partition, hidden ones included.
-- Throws 'ScontrolError'.
readBillingPerCpu :: IO BillingPerCpu
readBillingPerCpu = runSlurmCommand "scontrol" ["--all", "show", "partition", "--oneliner"] >>= \case
  Left failure -> throwIO (ScontrolFailed failure)
  Right out    -> either throwIO pure (parseBillingPerCpu (T.pack out))

-- | Reads the lines of @scontrol show partition --oneliner@, one for
-- each partition, such as (shortened)
--
-- > PartitionName=shared AllowGroups=ALL ... TRESBillingWeights=cpu=3600,mem=1800.00G,node=0
-- > PartitionName=main AllowGroups=ALL ... TRES=cpu=16,mem=40000M,node=1,billing=16
--
-- The first bills 3600 for a CPU; the second has no weights.
parseBillingPerCpu :: Text -> Either ScontrolError BillingPerCpu
parseBillingPerCpu = fmap (MkBillingPerCpu . Map.fromList . concat) . traverse partition . T.lines
  where
    partition :: Text -> Either ScontrolError [(Text, Rational)]
    partition line =
      case (valuesForKey "PartitionName=" line, valuesForKey "TRESBillingWeights=" line) of
        ([], []) | T.null (T.strip line) -> Right []
        ([_], [])           -> Right []
        ([name], [weights]) -> maybe [] (\weight -> [(name, weight)]) <$> cpuWeight line weights
        _ -> unreadable line "not one partition's name and at most one list of weights"

    -- The weight of a CPU in a list such as @cpu=3600,mem=1800.00G,node=0@,
    -- if the list has one and it is not zero.
    cpuWeight :: Text -> Text -> Either ScontrolError (Maybe Rational)
    cpuWeight line weights =
      case [ T.drop 1 value | (key, value) <- map (T.breakOn "=") (T.splitOn "," weights), T.toLower key == "cpu" ] of
        []      -> Right Nothing
        [value] -> case parseOnly (rational <* endOfInput) value of
          Right weight | weight > 0  -> Right (Just weight)
                       | weight == 0 -> Right Nothing
          _ -> unreadable line ("the weight of a CPU is not a number, zero or more: " <> T.unpack value)
        _       -> unreadable line "more than one weight of a CPU"

    unreadable :: Text -> String -> Either ScontrolError a
    unreadable line why = Left (ScontrolUnreadable line why)

    -- The values of the entries of a line that begin with the given key.
    valuesForKey :: Text -> Text -> [Text]
    valuesForKey key line = [ value | Just value <- map (T.stripPrefix key) (T.words line) ]
