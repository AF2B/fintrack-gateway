module FinTrack.Gateway.EdnTest (tests) where

import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as Text
import FinTrack.Gateway.Legacy.Edn (parse)
import FinTrack.Gateway.Legacy.Value (Old (..))
import Hedgehog (Property, forAll, property, (===))
import Hedgehog.Gen qualified as Gen
import Hedgehog.Range qualified as Range
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase, (@?=))
import Test.Tasty.Hedgehog (testProperty)

tests :: TestTree
tests =
  testGroup
    "EDN"
    [ testCase "every form that the first application wrote" $
        parse "#:a.b{:c nil, :_/d [1 2.5M], \"e f\" (:g/h), :i #uuid \"x\"}"
          @?= Just
            ( Fields
                ( Map.fromList
                    [ ("a.b-c", Absent)
                    , ("d", Items [Scalar "1", Scalar "2.5M"])
                    , ("e f", Items [Scalar "g-h"])
                    , ("a.b-i", Scalar "x")
                    ]
                )
            )
    , testCase "the space of an entry is dropped" $
        parse "#:fintrack.specs{:valor 1}" @?= Just (Fields (Map.fromList [("valor", Scalar "1")]))
    , testGroup
        "refused"
        [testCase (Text.unpack (Text.take 12 text)) (parse text @?= Nothing) | text <- broken]
    , testProperty "any text is read back" textRoundTrip
    ]
 where
  broken =
    ["", "{", "{:a", "{:a \"b", "{:a 1", "#", "[1", "1 2", "}", "\"\\x\"", "\"a\\"]
      <> [Text.replicate 9_000 "[" <> Text.replicate 9_000 "]", Text.replicate 9_000 "("]

textRoundTrip :: Property
textRoundTrip = property $ do
  text <-
    forAll
      ( Gen.text
          (Range.linear 0 50)
          (Gen.frequency [(3, Gen.unicode), (1, Gen.element ['"', '\\', '\n', '\t', '\r'])])
      )
  parse (written text) === Just (Scalar text)

-- | Writes a text as the first application did.
written :: Text -> Text
written text = "\"" <> Text.concatMap escaped text <> "\""
 where
  escaped = \case
    '"' -> "\\\""
    '\\' -> "\\\\"
    '\n' -> "\\n"
    '\t' -> "\\t"
    '\r' -> "\\r"
    letter -> Text.singleton letter
