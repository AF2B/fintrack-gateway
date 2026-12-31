-- | A value of an old file, the same for the two formats that the old applications wrote.
module FinTrack.Gateway.Legacy.Value
  ( Old (..)
  , field
  , fieldsOf
  , itemsOf
  , textOf
  , fromJson
  )
where

import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Char (isUpper, toLower)
import Data.Foldable (toList)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as Text
import FinTrack.Decimal qualified as Decimal

-- | A value of an old file.
data Old
  = -- | null, or a field that is not there
    Absent
  | -- | a text, a number, a keyword or an identifier, as it was written
    Scalar Text
  | Items [Old]
  | Fields (Map Text Old)
  deriving stock (Eq, Show)

-- | A field of an object.
field :: Text -> Old -> Old
field name = Map.findWithDefault Absent name . fieldsOf

-- | The fields of an object; anything else has none.
fieldsOf :: Old -> Map Text Old
fieldsOf = \case
  Fields fields -> fields
  _ -> Map.empty

-- | The items of a list; anything else has none.
itemsOf :: Old -> [Old]
itemsOf = \case
  Items items -> items
  _ -> []

-- | The text of a scalar; anything else has none.
textOf :: Old -> Text
textOf = \case
  Scalar text -> text
  _ -> ""

-- | Reads what the second application wrote.
fromJson :: Value -> Old
fromJson = \case
  Object fields ->
    Fields
      ( Map.fromList
          [(fromCamelCase (Key.toText name), fromJson value) | (name, value) <- KeyMap.toList fields]
      )
  Array items -> Items (map fromJson (toList items))
  String text -> Scalar text
  Number number -> Scalar (Decimal.render number)
  Bool _ -> Absent -- no field of the old files uses it
  Null -> Absent

-- | Turns @valorAlvo@ into @valor-alvo@, as the first application spelled it.
fromCamelCase :: Text -> Text
fromCamelCase = Text.concatMap $ \letter ->
  if isUpper letter then Text.pack ['-', toLower letter] else Text.singleton letter
