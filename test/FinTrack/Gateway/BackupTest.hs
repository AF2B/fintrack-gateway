module FinTrack.Gateway.BackupTest (tests) where

import Control.Concurrent.Async (cancel, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Monad (when)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson (Value (..), object, (.=))
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as LazyBytes
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Maybe (isJust)
import FinTrack.Calendar qualified as Calendar
import FinTrack.Gateway.Backup
import FinTrack.Gateway.Backup.Content (Content)
import FinTrack.Gateway.Backup.Content qualified as Content
import FinTrack.Service.Http.Action (Action, Context (..))
import FinTrack.Service.Http.Action qualified as Action
import FinTrack.Service.Log qualified as Log
import FinTrack.Service.Problem (Failure (..), Problem, invalidFields, invalidValue, unavailable)
import System.Timeout (timeout)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (Assertion, assertBool, testCase, (@?=))

tests :: TestTree
tests =
  testGroup
    "backup"
    [ testCase "what was exported comes back" $ do
        ledger <- newPart Works
        goals <- newPart Works
        exported <- run (export (keeperOf ledger) (keeperOf goals))
        exported @?= Right Backup{ledger = old, goals = old}
        let backup = Backup{ledger = old, goals = new}
            written = (`render` backup) <$> Calendar.parseDate "2026-04-15"
        (written >>= parse . LazyBytes.toStrict) @?= Just backup
    , testGroup
        "other files"
        [testCase (show content) (parse content @?= Nothing) | content <- otherFiles]
    , testGroup
        "an empty part would erase everything"
        [ testCase (show empty) $ do
            parse (fileWith empty full) @?= Nothing
            parse (fileWith full empty) @?= Nothing
        | empty <- ["null", "{}", " { } ", "[]", "\"\"", "0"]
        ]
    , testCase "a file with both parts" $ assertBool "accepted" (isJust (parse (fileWith full full)))
    , testCase "a restore replaces everything" (restoring Works Works Nothing)
    , testCase "goals that refuse the file change nothing" (restoring Works Refuses (Just invalidValue))
    , testCase "goals that fail bring the ledger back" (restoring Works Breaks (Just unavailable))
    , testCase "a ledger that fails changes nothing" (restoring Breaks Works (Just unavailable))
    , testCase "a ledger whose answer is lost goes back" (restoring LosesAnswer Works (Just unavailable))
    , testCase "a restore ends even when nobody waits for it" abandoned
    ]
 where
  full = "{\"a\":[]}"
  otherFiles =
    [ ""
    , "[]"
    , "{\"format\":\"other\",\"version\":2,\"ledger\":{\"a\":1},\"goals\":{\"a\":1}}"
    , "{\"format\":\"fintrack-backup\",\"version\":3,\"ledger\":{\"a\":1},\"goals\":{\"a\":1}}"
    , "{\"format\":\"fintrack-backup\",\"version\":2,\"ledger\":{\"a\":1}}"
    ]

fileWith :: ByteString -> ByteString -> ByteString
fileWith ledger goals =
  "{\"format\":\"fintrack-backup\",\"version\":2,\"exported_on\":\"2026-04-15\",\"ledger\":"
    <> ledger
    <> ",\"goals\":"
    <> goals
    <> "}"

-- | How a service behaves in a test.
data Behavior
  = Works
  | Refuses
  | Breaks
  | -- | it changes, and then tells that it failed, only once
    LosesAnswer
  deriving stock (Eq)

-- | A service that keeps a single value.
data Part = Part
  { content :: IORef Content
  , behavior :: IORef Behavior
  }

newPart :: Behavior -> IO Part
newPart behavior = Part <$> newIORef old <*> newIORef behavior

keeperOf :: Part -> Keeper
keeperOf part =
  Keeper
    { current = liftIO (readIORef part.content)
    , check = \_ -> do
        behavior <- liftIO (readIORef part.behavior)
        when (behavior == Refuses) (Action.refuseWith (invalidFields ["goals.budgets[0]"]))
    , replace = \value -> do
        behavior <- liftIO (readIORef part.behavior)
        when (behavior == Breaks) (Action.refuse unavailable)
        liftIO (writeIORef part.content value >> writeIORef part.behavior Works)
        when (behavior == LosesAnswer) (Action.refuse unavailable)
    }

-- | Restores a backup, and checks that both services changed, or that none did.
restoring :: Behavior -> Behavior -> Maybe Problem -> Assertion
restoring ledgerBehavior goalsBehavior expected = do
  ledger <- newPart ledgerBehavior
  goals <- newPart goalsBehavior
  result <- run (restore (keeperOf ledger) (keeperOf goals) Backup{ledger = new, goals = new})
  either (Just . (.problem)) (const Nothing) result @?= expected
  kept <- traverse (readIORef . (.content)) [ledger, goals]
  kept @?= maybe [new, new] (const [old, old]) expected

-- | The person leaves while the ledger changes: the goals still change.
abandoned :: Assertion
abandoned = do
  changing <- newEmptyMVar
  left <- newEmptyMVar
  finished <- newEmptyMVar
  ledger <- newPart Works
  goals <- newPart Works
  let slow = (keeperOf ledger){replace = \_ -> liftIO (putMVar changing () >> takeMVar left)}
      final = (keeperOf goals){replace = \_ -> liftIO (putMVar finished ())}
  withAsync (run (restore slow final Backup{ledger = new, goals = new})) $ \restoration -> do
    takeMVar changing
    cancel restoration
    putMVar left ()
    ended <- timeout 5_000_000 (takeMVar finished)
    ended @?= Just ()

run :: Action a -> IO (Either Failure a)
run = Action.run Context{requestId = "", logger = Log.silent}

old, new :: Content
old = Content.fromValue (object ["content" .= String "old"])
new = Content.fromValue (object ["content" .= String "new"])
