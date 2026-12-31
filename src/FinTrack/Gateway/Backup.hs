{-# LANGUAGE MultiWayIf #-}

-- | Gathers what every service keeps about a person in one file, and puts it back.
module FinTrack.Gateway.Backup
  ( -- * The file
    Backup (..)
  , parse
  , render

    -- * The services
  , Keeper (..)
  , keeper
  , export
  , restore
  )
where

import Control.Concurrent.Async qualified as Async
import Control.Monad (guard, void)
import Control.Monad.Except (catchError, liftEither, throwError)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Reader (ask)
import Data.Aeson (Value (..), encode, object, withObject, (.:), (.=))
import Data.Aeson qualified as Json
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy (LazyByteString)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import FinTrack.Calendar (Date)
import FinTrack.Service.Client (Client)
import FinTrack.Service.Client qualified as Client
import FinTrack.Service.Http.Action (Action)
import FinTrack.Service.Http.Action qualified as Action
import FinTrack.Service.Http.Combinators (Owner)
import FinTrack.Service.Problem (invalidFields)
import Network.HTTP.Client (Request (..), RequestBody (..))
import Network.HTTP.Types (methodPut, status204, status400, status422, statusCode)

-- | The parts of a backup. The gateway does not look inside them.
data Backup = Backup
  { ledger :: Value
  , goals :: Value
  }
  deriving stock (Eq, Show)

-- | Tells a file of this platform from any other JSON.
format :: Text
format = "fintrack-backup"

-- | It changes when an older gateway could not read the file.
version :: Int
version = 2

-- | Reads a file of this platform.
parse :: ByteString -> Maybe Backup
parse content = do
  file <- Json.decodeStrict content
  (found, ledger, goals) <- parseMaybe parts file
  guard (found == (format, version) && all hasContent [ledger, goals])
  pure Backup{ledger, goals}
 where
  parts = withObject "backup" $ \fields -> do
    found <- (,) <$> fields .: "format" <*> fields .: "version"
    (found,,) <$> fields .: "ledger" <*> fields .: "goals"

-- | Every export has something in each part, even for a person without any data. A service
-- would read an empty one as an order to erase everything.
hasContent :: Value -> Bool
hasContent = \case
  Object fields -> not (KeyMap.null fields)
  _ -> False

-- | Writes the file that 'parse' reads.
render
  :: Date
  -- ^ the day of the export
  -> Backup
  -> LazyByteString
render exportedOn backup =
  encode $
    object
      [ "format" .= format
      , "version" .= version
      , "exported_on" .= exportedOn
      , "ledger" .= backup.ledger
      , "goals" .= backup.goals
      ]

-- | A service that keeps part of the data of a person.
data Keeper = Keeper
  { current :: Action Value
  -- ^ everything that it keeps
  , check :: Value -> Action ()
  -- ^ refuses what it would not accept, and changes nothing
  , replace :: Value -> Action ()
  -- ^ puts something in the place of everything that it keeps
  }

-- | The part of a remote service.
keeper
  :: Text
  -- ^ its name, to tell where an invalid item is
  -> Client
  -> Owner
  -> Keeper
keeper name client owner =
  Keeper
    { current = Client.get client owner path []
    , check = send "true"
    , replace = send "false"
    }
 where
  path = "/backup"
  send dryRun content = do
    (status, answer) <-
      Client.exchange client owner path [("dry_run", dryRun)] $ \request ->
        request{method = methodPut, requestBody = RequestBodyLBS (encode content)}
    if
      | status == status204 -> pure ()
      | status `elem` [status400, status422] -> Action.refuseWith (invalidFields (refusedBy answer))
      | otherwise -> Client.unusable client path ("status" .= statusCode status)
  -- Without fields, the whole part is what is wrong.
  refusedBy answer = case fromMaybe [] (Json.decode answer >>= parseMaybe (withObject "problem" (.: "fields"))) of
    [] -> [name]
    fields -> map ((name <> ".") <>) fields

-- | Gathers the data of a person.
export
  :: Keeper
  -- ^ the ledger
  -> Keeper
  -- ^ the goals
  -> Action Backup
export ledger goals = uncurry Backup <$> Action.concurrently ledger.current goals.current

-- | Replaces the data of a person in every service, or in none. Both check the file before
-- either one changes, and the ledger goes back to what it was when a change still fails.
restore
  :: Keeper
  -- ^ the ledger
  -> Keeper
  -- ^ the goals
  -> Backup
  -> Action ()
restore ledger goals backup = do
  void (Action.concurrently (ledger.check backup.ledger) (goals.check backup.goals))
  previous <- ledger.current
  toTheEnd ((ledger.replace backup.ledger >> goals.replace backup.goals) `catchError` undo previous)
 where
  -- The ledger may have changed even when it seems to have failed: only its answer was lost.
  undo previous failed = (ledger.replace previous `catchError` const (pure ())) >> throwError failed

-- | Goes on even when nobody waits for the answer anymore: to stop halfway would mix two
-- sets of data. The time limits of each request end it.
toTheEnd :: Action a -> Action a
toTheEnd action = do
  context <- ask
  liftIO (Async.async (Action.run context action) >>= Async.wait) >>= liftEither
