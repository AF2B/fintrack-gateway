-- | Takes the parts of a JSON object apart without reading what is in them. A backup may
-- have 64 MB, and as values in memory it would take more than ten times that.
--
-- It only finds where each value ends. Whether a value is valid is up to who reads it.
module FinTrack.Gateway.Backup.Content
  ( Content
  , bytesOf
  , fromValue
  , fromBytes
  , membersOf
  )
where

import Control.Monad (guard)
import Data.Aeson (ToJSON, decodeStrict, encode)
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.ByteString.Char8 qualified as Characters
import Data.ByteString.Lazy qualified as LazyBytes
import Data.Text (Text)

-- | A JSON object with something in it, still as text.
newtype Content = Content ByteString
  deriving stock (Eq, Show)

-- | The text of the object.
bytesOf :: Content -> ByteString
bytesOf (Content bytes) = bytes

-- | Writes something that is always an object.
fromValue :: (ToJSON a) => a -> Content
fromValue = Content . LazyBytes.toStrict . encode

-- | Accepts a whole object. Nothing means that it is cut, empty, or something else.
fromBytes :: ByteString -> Maybe Content
fromBytes bytes = do
  (value, rest) <- takeValue bytes
  inside <- Bytes.stripPrefix "{" value
  guard (withoutSpaces inside /= "}" && Bytes.null (withoutSpaces rest))
  pure (Content value)

-- | The name and the text of each member of an object.
membersOf :: ByteString -> Maybe [(Text, ByteString)]
membersOf object = do
  inside <- withoutSpaces <$> Bytes.stripPrefix "{" (withoutSpaces object)
  case Bytes.stripPrefix "}" inside of
    Just rest -> [] <$ guard (Bytes.null (withoutSpaces rest))
    Nothing -> membersAt inside

membersAt :: ByteString -> Maybe [(Text, ByteString)]
membersAt text = do
  (quoted, afterName) <- takeValue text
  name <- decodeStrict quoted
  (value, afterValue) <- Bytes.stripPrefix ":" (withoutSpaces afterName) >>= takeValue
  ((name, value) :) <$> case Characters.uncons (withoutSpaces afterValue) of
    Just (',', next) -> membersAt next
    Just ('}', rest) | Bytes.null (withoutSpaces rest) -> Just []
    _ -> Nothing

-- | Gives the value at the start of a text, and what comes after it.
takeValue :: ByteString -> Maybe (ByteString, ByteString)
takeValue text = do
  size <- endOfValue start
  guard (size > 0)
  pure (Bytes.splitAt size start)
 where
  start = withoutSpaces text

-- | Finds where the value at the start of a text ends. A number or a word ends where
-- something else starts, so one at the very end of the text counts as cut.
endOfValue :: ByteString -> Maybe Int
endOfValue text = from 0 0
 where
  from :: Int -> Int -> Maybe Int
  from depth position =
    text Characters.!? position >>= \case
      '"' -> endOfString text next >>= after depth
      '{' -> from (depth + 1) next
      '[' -> from (depth + 1) next
      '}' -> closing
      ']' -> closing
      character | depth == 0 && endsWord character -> Just position
      _ -> from depth next
   where
    next = position + 1
    closing = if depth == 0 then Just position else after (depth - 1) next
  after depth position = if depth == 0 then Just position else from depth position
  endsWord character = character == ',' || character == ':' || isSpace character

-- | Finds where a string ends, from its first character.
endOfString :: ByteString -> Int -> Maybe Int
endOfString text position =
  text Characters.!? position >>= \case
    '"' -> Just (position + 1)
    '\\' -> endOfString text (position + 2)
    _ -> endOfString text (position + 1)

withoutSpaces :: ByteString -> ByteString
withoutSpaces = Characters.dropWhile isSpace

-- | The only spaces of JSON.
isSpace :: Char -> Bool
isSpace character = character `elem` [' ', '\n', '\r', '\t']
