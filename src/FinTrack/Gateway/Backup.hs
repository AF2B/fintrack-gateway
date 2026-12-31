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
import Data.Aeson (ToJSON, decode, decodeStrict, encode, withObject, (.:), (.=))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder, byteString, lazyByteString, toLazyByteString)
import Data.ByteString.Lazy (LazyByteString)
import Data.ByteString.Lazy qualified as LazyBytes
import Data.List (intersperse)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import FinTrack.Calendar (Date)
import FinTrack.Gateway.Backup.Content (Content)
import FinTrack.Gateway.Backup.Content qualified as Content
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
  { ledger :: Content
  , goals :: Content
  }
  deriving stock (Eq, Show)

-- | Tells a file of this platform from any other JSON.
format :: Text
format = "fintrack-backup"

-- | It changes when an older gateway could not read the file.
version :: Int
version = 2

-- | Reads a file of this platform. Every export has something in each part, even for a
-- person without any data: a service would read an empty one as an order to erase everything.
parse :: ByteString -> Maybe Backup
parse file = do
  members <- Content.membersOf file
  let member name = lookup name members
  found <- (,) <$> (member "format" >>= decodeStrict) <*> (member "version" >>= decodeStrict)
  guard (found == (format, version))
  Backup <$> (member "ledger" >>= Content.fromBytes) <*> (member "goals" >>= Content.fromBytes)

-- | Writes the file that 'parse' reads.
render
  :: Date
  -- ^ the day of the export
  -> Backup
  -> LazyByteString
render exportedOn backup =
  toLazyByteString ("{" <> mconcat (intersperse "," members) <> "}")
 where
  members =
    [ member "format" (json format)
    , member "version" (json version)
    , member "exported_on" (json exportedOn)
    , member "ledger" (byteString (Content.bytesOf backup.ledger))
    , member "goals" (byteString (Content.bytesOf backup.goals))
    ]
  member :: Text -> Builder -> Builder
  member name value = json name <> ":" <> value
  json :: (ToJSON a) => a -> Builder
  json = lazyByteString . encode

-- | A service that keeps part of the data of a person.
data Keeper = Keeper
  { current :: Action Content
  -- ^ everything that it keeps
  , check :: Content -> Action ()
  -- ^ refuses what it would not accept, and changes nothing
  , replace :: Content -> Action ()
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
    { current
    , check = send "true"
    , replace = send "false"
    }
 where
  path = "/backup"
  -- An answer that was cut would become a backup that nobody can restore.
  current = do
    answer <- LazyBytes.toStrict <$> Client.send client owner path [] id
    maybe
      (Client.unusable client path ("error" .= ("the answer is not whole" :: Text)))
      pure
      (Content.fromBytes answer)
  send dryRun content = do
    (status, answer) <-
      Client.exchange client owner path [("dry_run", dryRun)] $ \request ->
        request{method = methodPut, requestBody = RequestBodyBS (Content.bytesOf content)}
    if
      | status == status204 -> pure ()
      | status `elem` [status400, status422] -> Action.refuseWith (invalidFields (refusedBy answer))
      | otherwise -> Client.unusable client path ("status" .= statusCode status)
  -- Without fields, the whole part is what is wrong.
  refusedBy answer = case fromMaybe [] (decode answer >>= parseMaybe (withObject "problem" (.: "fields"))) of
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
