{-# LANGUAGE DeriveAnyClass        #-}
{-# LANGUAGE DerivingStrategies    #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase            #-}
{-# LANGUAGE NoFieldSelectors      #-}
{-# LANGUAGE OverloadedRecordDot   #-}
{-# LANGUAGE OverloadedStrings     #-}
{-# LANGUAGE StrictData            #-}

-- | A limit on what the Slurm jobs that one program submits may cost.
--
-- A job is counted as Slurm bills it: by the @billing@ figure of the
-- job in Slurm's accounting, in units of what the job's partition bills
-- for one CPU ('Hyperion.Slurm.BillingWeights'), times the time. That is
-- the CPUs allocated to the job, or more where the cluster also bills
-- for other resources, such as memory beyond a CPU's share. Until the
-- accounting knows a job, the CPUs it asks for stand in.
--
-- So the limit is exact for a cluster that bills a job for the CPUs it
-- asks for. Where Slurm allocates and bills more (whole cores for
-- hardware threads, whole nodes for parts of nodes, memory), a job is let in by
-- the smaller figure and counted by the larger one once the accounting
-- has it, and the jobs let in before that can together pass the limit,
-- by at most the ratio of the two figures. A warning is logged when
-- they do; nothing is cancelled.
--
-- A job counts at its time limit from the moment it is to be submitted
-- until it has ended, and from then on at the time it ran. So the
-- budget also limits how many jobs are out at once: those whose time
-- limits fit in what is left.
--
-- A job that does not fit is not submitted while it does not fit. Its
-- launch waits for the jobs that are out, which may end before their
-- time limits and leave room, and nothing is cancelled. If none is out
-- and the job still does not fit, the launch throws 'BudgetExhausted'.
--
-- The jobs are followed through Slurm's accounting (@sacct@), which
-- must work on the cluster: 'withBudget' asks it once before anything
-- is submitted (unless the limit is zero), and asks Slurm once for the
-- partitions' billing weights. If it stops answering later, no job counts as ended
-- until it answers again, and launches wait.
--
-- A job counts as ended the first time the accounting says so. That is
-- final because Slurm does not put a job back in the queue: every job
-- is submitted with @--no-requeue@ ('Hyperion.Slurm.Sbatch').
module Hyperion.Slurm.Budget
  ( -- * The limit
    BudgetLimit
  , limitInCoreHours
  , zeroBudget
  , limitAmount
    -- * The budget
  , Budget
  , budgetLimit
  , withBudget
  , JobSize (..)
  , jobSize
  , submitWithin
  , BudgetExhausted (..)
    -- * The count
  , CoreSeconds (..)
  , inCoreHours
  , Ledger (..)
  , emptyLedger
  , committed
  , readLedger
    -- * The parts of 'withBudget' and 'submitWithin'
  , Admission (..)
  , admission
  , newBudget
  , updateLedger
  , UnknownJobs (..)
  , withBudgetEvery
  ) where

import Control.Concurrent            (threadDelay)
import Control.Concurrent.Async      (Async, link, withAsync)
import Control.Concurrent.STM        (TVar, atomically, check, modifyTVar',
                                      newTVarIO, readTVar, readTVarIO,
                                      writeTVar)
import Control.Exception             (Exception, finally, mask, onException,
                                      throwIO, try)
import Control.Monad                 (forM_, unless, when)
import Data.Aeson                    ((.=))
import Data.List.NonEmpty            qualified as NonEmpty
import Data.Map.Strict               (Map)
import Data.Map.Strict               qualified as Map
import Data.Set                      (Set)
import Data.Set                      qualified as Set
import Data.Time.Clock               (NominalDiffTime)
import Hyperion.Log                  qualified as Log
import Hyperion.Slurm.BillingWeights (BillingPerCpu, billingPerCpuIn,
                                      readBillingPerCpu, unweighted)
import Hyperion.Slurm.JobId          (JobNumber, jobNumberText)
import Hyperion.Slurm.Sacct          (JobAccount (..), JobState (..),
                                      SacctError, checkSacctAnswers,
                                      getJobAccounts)
import Hyperion.Slurm.Sbatch         (SbatchOptions (..))
import Hyperion.Util                 (nominalDiffTimeToMicroseconds)

-- | An amount of what a budget counts: what Slurm bills for one CPU,
-- for one second.
newtype CoreSeconds = MkCoreSeconds Integer
  deriving stock (Show)
  deriving newtype (Eq, Ord, Num)

-- | For log lines and messages.
inCoreHours :: CoreSeconds -> Double
inCoreHours (MkCoreSeconds seconds) = fromInteger seconds / 3600

-- | The most that a program's jobs may cost: a finite amount, not
-- negative. With a limit of zero no job can be submitted.
newtype BudgetLimit = MkBudgetLimit CoreSeconds
  deriving stock (Show)

-- | A limit of the given number of core-hours, in whole core-seconds,
-- or 'Nothing' if the number is not finite or is negative.
limitInCoreHours :: Double -> Maybe BudgetLimit
limitInCoreHours hours
  | isNaN hours || isInfinite hours || hours < 0 = Nothing
  | otherwise = Just (MkBudgetLimit (MkCoreSeconds (floor (toRational hours * 3600))))

-- | The limit of a program that is given none: zero, so that it cannot
-- submit a job.
zeroBudget :: BudgetLimit
zeroBudget = MkBudgetLimit 0

-- | The amount that a limit allows.
limitAmount :: BudgetLimit -> CoreSeconds
limitAmount (MkBudgetLimit amount) = amount

-- | What a job that has not ended can cost at most.
data JobSize = MkJobSize
  { -- | The CPUs that Slurm bills the job like: its billing figure in
    -- units of what its partition bills for one CPU. Until the
    -- accounting has given the figure, the CPUs the job asks for.
    billedCores :: Rational
  , timeLimit   :: NominalDiffTime
  } deriving stock (Eq, Show)

-- | The size of a job with the given options, before Slurm has it: the
-- CPUs it asks for (the nodes times the tasks per node), and its time
-- limit.
jobSize :: SbatchOptions -> JobSize
jobSize opts = MkJobSize
  { billedCores = toRational (opts.nodes * opts.nTasksPerNode)
  , timeLimit   = opts.time
  }

-- | What a job costs if it runs to its time limit.
costAtTimeLimit :: JobSize -> CoreSeconds
costAtTimeLimit job = costOfCores job.billedCores job.timeLimit

-- | The cost of the given number of cores for the given time, to the
-- whole core-second above.
costOfCores :: Rational -> NominalDiffTime -> CoreSeconds
costOfCores cores time = MkCoreSeconds (ceiling (cores * toRational time))

-- | The jobs of a program so far.
data Ledger = MkLedger
  { -- | The cost of the jobs that have ended
    used       :: CoreSeconds
    -- | The cost, at their time limits, of the jobs that are being
    -- submitted and have no number yet
  , submitting :: CoreSeconds
    -- | The jobs that are submitted and have not ended
  , unended    :: Map JobNumber JobSize
  } deriving stock (Eq, Show)

-- | No job so far.
emptyLedger :: Ledger
emptyLedger = MkLedger { used = 0, submitting = 0, unended = Map.empty }

-- | The cost of the jobs that have ended, plus that of every other job
-- at its time limit.
committed :: Ledger -> CoreSeconds
committed ledger = ledger.used + ledger.submitting + sum (fmap costAtTimeLimit ledger.unended)

data Admission
  = -- | The job fits.
    Admit
    -- | The job does not fit now, and jobs are out. It may fit when
    -- they have ended, since a job can use less than its time limit.
  | Wait
    -- | The job does not fit, and no job is out.
  | Refuse
  deriving stock (Eq, Show)

-- | Whether a job of the given cost at its time limit may be submitted.
admission :: BudgetLimit -> Ledger -> CoreSeconds -> Admission
admission limit ledger job
  | committed ledger + job <= limitAmount limit       = Admit
  | ledger.submitting == 0 && Map.null ledger.unended = Refuse
  | otherwise                                         = Wait

-- | A limit and the jobs counted against it.
data Budget = MkBudget
  { limit         :: BudgetLimit
  , billingPerCpu :: BillingPerCpu
  , ledger        :: TVar Ledger
  }

budgetLimit :: Budget -> BudgetLimit
budgetLimit budget = budget.limit

-- | The jobs counted against a budget so far.
readLedger :: Budget -> IO Ledger
readLedger budget = readTVarIO budget.ledger

-- | A job does not fit in the budget, and no job is out that could
-- still use less than its time limit.
data BudgetExhausted = MkBudgetExhausted
  { limitInCoreHours   :: Double
    -- | The cost of the jobs that have ended
  , usedInCoreHours    :: Double
    -- | The cost of the refused job at its time limit
  , jobCostInCoreHours :: Double
  } deriving stock (Show)
    deriving anyclass (Exception)

-- | A budget with nothing counted, for a cluster with the given billing
-- weights, whose jobs nobody follows: see 'withBudget'.
newBudget :: BudgetLimit -> BillingPerCpu -> IO Budget
newBudget limit billingPerCpu = do
  ledger <- newTVarIO emptyLedger
  pure MkBudget { limit = limit, billingPerCpu = billingPerCpu, ledger = ledger }

-- | Runs an action with a new budget. While it runs, Slurm's accounting
-- is asked about the jobs that have not ended, all in one call, at
-- intervals of 'timeBetweenUpdates'. Throws 'SacctError' or
-- 'Hyperion.Slurm.BillingWeights.ScontrolError', before the action is
-- run, if the accounting or the partitions' billing weights cannot be
-- asked for.
withBudget :: BudgetLimit -> (Budget -> IO a) -> IO a
withBudget = withBudgetEvery timeBetweenUpdates

-- | A job that has ended frees the room it did not use within this
-- time. One call of @sacct@ for all jobs in this time is a light load on
-- the cluster's accounting.
timeBetweenUpdates :: NominalDiffTime
timeBetweenUpdates = 30

-- | 'withBudget' with the given interval between the questions to the accounting.
withBudgetEvery :: NominalDiffTime -> BudgetLimit -> (Budget -> IO a) -> IO a
withBudgetEvery interval limit body = do
  -- Without the accounting no job would ever count as ended, and after
  -- the first jobs every launch would wait for ever. A program that
  -- cannot submit a job needs no accounting, and may run where there is
  -- no Slurm.
  billingPerCpu <- if limitAmount limit == 0
    then pure unweighted
    else checkSacctAnswers >> readBillingPerCpu
  budget <- newBudget limit billingPerCpu
  withAsync (updateLedgerRepeatedly interval budget) $ \updating -> do
    -- An exception there is a bug, and it ends the program, for the
    -- same reason.
    link (updating :: Async ())
    body budget `finally` logLedger budget
  where
    -- The jobs last told to shut down have not ended yet for the
    -- accounting, so their cost can only be bounded here.
    logLedger budget = do
      ledger <- readLedger budget
      Log.info "Core-hours used by the jobs that have ended" (inCoreHours ledger.used)
      Log.info "Jobs that have not ended, and the core-hours they use at most"
        (Map.keys ledger.unended, inCoreHours (committed ledger - ledger.used))

updateLedgerRepeatedly :: NominalDiffTime -> Budget -> IO a
updateLedgerRepeatedly interval budget = go (MkUnknownJobs Set.empty)
  where
    -- The accounting lags a submission by a few seconds, so a job is
    -- reported only when it is unknown twice in a row.
    go (MkUnknownJobs unknownBefore) = do
      threadDelay (nominalDiffTimeToMicroseconds interval)
      unknownNow <- try (updateLedger budget) >>= \case
        Right (MkUnknownJobs unknown) -> do
          let unknownTwice = Set.intersection unknownBefore unknown
          unless (Set.null unknownTwice) $
            Log.warn "Slurm's accounting does not know these jobs, which count at their time limits"
              (Set.toList unknownTwice)
          pure (MkUnknownJobs unknown)
        Left (e :: SacctError) -> do
          Log.warn "Could not read the jobs' accounts; they count at their time limits" e
          pure (MkUnknownJobs unknownBefore)
      go unknownNow

-- | The jobs of a budget that Slurm's accounting does not know, or not yet.
newtype UnknownJobs = MkUnknownJobs (Set JobNumber)
  deriving stock (Eq, Show)

-- | Asks Slurm's accounting once about the jobs that have not ended. A
-- job that has ended is counted at what it used; another is counted at
-- its time limit with the billing figure the accounting gives. Throws
-- 'SacctError'.
updateLedger :: Budget -> IO UnknownJobs
updateLedger budget = do
  asked <- Map.keys . (.unended) <$> readLedger budget
  case NonEmpty.nonEmpty asked of
    Nothing -> pure (MkUnknownJobs Set.empty)
    Just jobs -> do
      accounts <- getJobAccounts jobs
      (before, after) <- atomically $ do
        before <- readTVar budget.ledger
        let after = Map.foldlWithKey'
              (\ledger job account -> recordAccount budget.billingPerCpu job account ledger)
              before accounts
        writeTVar budget.ledger $! after
        pure (before, after)
      forM_ (Map.toList (Map.restrictKeys accounts (Map.keysSet before.unended))) $ \case
        (_, MkJobAccount { state = NotEnded }) -> pure ()
        (job, account@MkJobAccount { state = Ended how }) ->
          Log.event "Job ended"
            [ "job"           .= jobNumberText job
            , "state"         .= how
            , "coreHoursUsed" .= inCoreHours (jobCost budget.billingPerCpu account)
            ]
      when (after.used /= before.used) $
        Log.event "Budget"
          [ "coreHoursUsed"   .= inCoreHours after.used
          , "coreHoursBudget" .= limitHours
          ]
      -- Only a job billed for more than the CPUs it asked for does this.
      when (committed after > limitAmount budget.limit && committed after > committed before) $
        Log.warn "Slurm bills jobs for more than they asked for, and the jobs so far can cost \
                 \more than the budget (core-hours they can cost, and the budget)"
          (inCoreHours (committed after), limitHours)
      pure (MkUnknownJobs (Set.fromList asked `Set.difference` Map.keysSet accounts))
  where
    limitHours = inCoreHours (limitAmount budget.limit)

-- | The CPUs that Slurm bills a job like: its billing figure in units
-- of what its partition bills for one CPU.
coresBilledFor :: BillingPerCpu -> JobAccount -> Rational
coresBilledFor billingPerCpu account =
  fromInteger account.billing / billingPerCpuIn billingPerCpu account.partition

-- | What a job that has ended cost.
jobCost :: BillingPerCpu -> JobAccount -> CoreSeconds
jobCost billingPerCpu account = costOfCores (coresBilledFor billingPerCpu account) account.elapsed

-- | The ledger after the accounting's word on one of its unended jobs.
-- A job that is not among them is left alone.
recordAccount :: BillingPerCpu -> JobNumber -> JobAccount -> Ledger -> Ledger
recordAccount billingPerCpu job account ledger =
  case (Map.lookup job ledger.unended, account.state) of
    (Nothing, _) -> ledger
    (Just unended, NotEnded) ->
      let billed = MkJobSize
            { billedCores = coresBilledFor billingPerCpu account, timeLimit = unended.timeLimit }
      in ledger { unended = Map.insert job billed ledger.unended }
    (Just _, Ended _) -> ledger
      { used    = ledger.used + jobCost billingPerCpu account
      , unended = Map.delete job ledger.unended
      }

-- | Submits a job once the budget has room for it at its time limit,
-- and counts it. While jobs are out and the job does not fit, it waits
-- for them. Throws 'BudgetExhausted' if the job does not fit and no job
-- is out.
submitWithin :: Budget -> JobSize -> IO JobNumber -> IO JobNumber
submitWithin budget size submit = mask $ \restore -> do
  -- Exceptions are masked from the moment the room is reserved until
  -- the job is counted, so that neither is lost. The wait for room and
  -- 'submit' run as the caller runs: where the caller has masked
  -- exceptions too (the first action of a bracket), they can still be
  -- stopped, since they block.
  reserve restore False
  job <- restore submit `onException` atomically (modifyTVar' budget.ledger doneSubmitting)
  atomically $ modifyTVar' budget.ledger $ \ledger ->
    (doneSubmitting ledger) { unended = Map.insert job size ledger.unended }
  pure job
  where
    cost = costAtTimeLimit size
    doneSubmitting ledger = ledger { submitting = ledger.submitting - cost }

    reserve :: (forall b . IO b -> IO b) -> Bool -> IO ()
    reserve restore hasWaited = do
      (decision, seen) <- atomically $ do
        ledger <- readTVar budget.ledger
        let decision = admission budget.limit ledger cost
        when (decision == Admit) $
          modifyTVar' budget.ledger (\l -> l { submitting = l.submitting + cost })
        pure (decision, ledger)
      case decision of
        Admit -> pure ()
        Refuse -> throwIO MkBudgetExhausted
          { limitInCoreHours   = inCoreHours (limitAmount budget.limit)
          , usedInCoreHours    = inCoreHours seen.used
          , jobCostInCoreHours = inCoreHours cost
          }
        Wait -> do
          unless hasWaited $
            Log.info "A job waits for room in the budget (core-hours: job, all jobs so far, budget)"
              ( inCoreHours cost
              , inCoreHours (committed seen)
              , inCoreHours (limitAmount budget.limit)
              )
          restore $ atomically $ readTVar budget.ledger >>= check . (/= seen)
          reserve restore True
