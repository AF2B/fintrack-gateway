-- | Reads EDN, the format of the first application: only what it wrote, which is maps,
-- vectors, lists, texts, numbers, keywords and tagged identifiers.
module FinTrack.Gateway.Legacy.Edn
  ( parse
  )
where

import Control.Applicative (empty)
import Control.Monad (guard)
import Control.Monad.State.Strict (StateT (..), evalStateT, gets, modify', state)
import Data.Char (isSpace)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as Text
import FinTrack.Gateway.Legacy.Value (Old (..))

-- | Takes what it reads from the start of a text. Nothing means that the text is not EDN.
type Reader = StateT Text Maybe

-- | Reads a file that has a single value.
parse :: Text -> Maybe Old
parse = evalStateT $ do
  root <- value maximumDepth
  skipBlank
  end <- gets Text.null
  guard end
  pure root
 where
  -- Far above what the application wrote.
  maximumDepth = 32

value
  :: Int
  -- ^ how many levels may still be inside this one
  -> Reader Old
value depth = do
  guard (depth > 0)
  skipBlank
  peek >>= \case
    Just '{' -> skip >> object "" depth
    Just '[' -> skip >> Items <$> list ']' depth
    Just '(' -> skip >> Items <$> list ')' depth
    Just '"' -> skip >> Scalar <$> quoted
    Just '#' -> skip >> tagged depth
    _ -> scalarOf <$> word
 where
  scalarOf = \case
    "nil" -> Absent
    text -> Scalar (fieldName "" text)

-- | Reads @#uuid "..."@ as its text, and @#:space{...}@ as a map whose names share a space.
tagged :: Int -> Reader Old
tagged depth = do
  tag <- word
  next <- peek
  case Text.stripPrefix ":" tag of
    Just space | next == Just '{' -> skip >> object (space <> "/") depth
    _ -> value (depth - 1)

object :: Text -> Int -> Reader Old
object space depth = Fields . Map.fromList <$> untilClosed '}' ((,) <$> name <*> value (depth - 1))
 where
  name =
    peek >>= \case
      Just '"' -> skip >> quoted
      _ -> fieldName space <$> word

list :: Char -> Int -> Reader [Old]
list end depth = untilClosed end (value (depth - 1))

-- | Reads items up to the character that closes them.
untilClosed :: Char -> Reader a -> Reader [a]
untilClosed end item = do
  skipBlank
  next <- peek
  if next == Just end then [] <$ skip else (:) <$> item <*> untilClosed end item

-- | Reads a text whose first quote was already taken.
quoted :: Reader Text
quoted = do
  plain <- state (Text.span (`notElem` ['"', '\\']))
  taken >>= \case
    '"' -> pure plain
    _ -> do
      letter <- taken >>= maybe empty pure . (`lookup` escapes)
      ((plain <> Text.singleton letter) <>) <$> quoted
 where
  escapes = [('"', '"'), ('\\', '\\'), ('n', '\n'), ('t', '\t'), ('r', '\r'), ('b', '\b'), ('f', '\f')]

-- | Reads up to the next blank or delimiter.
word :: Reader Text
word = do
  text <- state (Text.break (\letter -> isBlank letter || letter `elem` delimiters))
  text <$ guard (not (Text.null text))
 where
  delimiters = "()[]{}\";" :: String

peek :: Reader (Maybe Char)
peek = gets (fmap fst . Text.uncons)

taken :: Reader Char
taken = StateT Text.uncons

skip :: Reader ()
skip = modify' (Text.drop 1)

skipBlank :: Reader ()
skipBlank = modify' (Text.dropWhile isBlank)

isBlank :: Char -> Bool
isBlank letter = letter == ',' || isSpace letter

-- | Drops what qualifies a keyword: @:orcamentos\/por-mes@ becomes @orcamentos-por-mes@, as
-- the second application spells it.
fieldName
  :: Text
  -- ^ the space that the names of the map share
  -> Text
  -> Text
fieldName space text = case Text.stripPrefix ":" text of
  Nothing -> text
  Just keyword -> Text.replace "/" "-" (without entrySpace (qualified keyword))
 where
  -- An underscore marks a name without a space inside a map that has one.
  qualified keyword = fromMaybe (space <> keyword) (Text.stripPrefix "_/" keyword)
  without prefix name = fromMaybe name (Text.stripPrefix prefix name)
  entrySpace = "fintrack.specs/"
