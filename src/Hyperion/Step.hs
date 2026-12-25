{-# LANGUAGE DeriveAnyClass     #-}
{-# LANGUAGE DerivingStrategies #-}

-- | Computations in steps that can be stopped and gone on with. The state after
-- each step is saved, and a computation that is started again goes on from the
-- last state that was saved.
--
-- What to put where:
--
-- * The state has what was found so far, and only that: every save writes all of
--   it. What can be computed again, or is only useful to one process, is kept in
--   the monad of the steps, for example with 'Control.Monad.State.StateT'. Large
--   data goes in files, and their paths in the state.
--
-- * The key under which a state is saved has everything that the results of the
--   steps depend on. It does not have the condition for stopping, such as a
--   tolerance, which is an argument of the step: with another one, the
--   computation goes on from the same state.
--
-- * If the type of the state or its meaning changes, the 'Hyperion.Database.KeyValMap' gets a new
--   name. An old state can be read without an error and still be wrong: a field of
--   type 'Maybe' that was renamed is read as 'Nothing'.
module Hyperion.Step
  ( NextStep (..)
  , Step (..)
  , runSteps
  , StateUnchanged (..)
  ) where

import Control.Monad.Catch (Exception, MonadThrow, throwM)
import Data.Aeson          (FromJSON, ToJSON)
import GHC.Generics        (Generic)

-- | Whether a computation goes on, or has ended with a result.
data NextStep s a = Continue s | Done a
  deriving stock (Eq, Ord, Show, Generic, Functor)
  deriving anyclass (FromJSON, ToJSON)

-- | What to do in a state of type @s@: end with a result, or run an action that
-- gives the next state. The end is decided without an action, so nothing
-- expensive is done whose result is not saved.
newtype Step m s a = MkStep { runStep :: s -> NextStep (m s) a }
  deriving stock Functor

-- | A step gave the state that it was given. It would do so forever.
data StateUnchanged = MkStateUnchanged
  deriving stock (Eq, Show)
  deriving anyclass Exception

-- | Go through the steps from the given state. Each new state is given to the
-- first argument, which saves it, before the next step.
--
-- A step that is stopped before its state is saved runs again, so what it does
-- besides must be safe to repeat. Only one process at a time may work on a saved
-- state: the one saved last counts, and a second process could set the computation
-- back.
runSteps :: (MonadThrow m, Eq s) => (s -> m ()) -> Step m s a -> s -> m a
runSteps save step = go
  where
    go s = case runStep step s of
      Done a           -> pure a
      Continue getNext -> do
        next <- getNext
        if next == s
          then throwM MkStateUnchanged
          else save next >> go next
