module FinTrack.Gateway.LegacyTest (tests) where

import Data.Aeson (Value (..), object, toJSON, (.=))
import Data.Aeson qualified as Json
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.ByteString.Lazy qualified as LazyBytes
import Data.Either (fromLeft)
import Data.Foldable (toList)
import Data.List (nub)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.UUID.Types (UUID)
import Data.UUID.Types qualified as Uuid
import FinTrack.Calendar (Date)
import FinTrack.Calendar qualified as Calendar
import FinTrack.Gateway.Legacy
import FinTrack.Service.Testing ((./))
import Hedgehog (Property, annotateShow, assert, forAll, property)
import Hedgehog.Gen qualified as Gen
import Hedgehog.Range qualified as Range
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (Assertion, assertFailure, testCase, (@?=))
import Test.Tasty.Hedgehog (testProperty)

tests :: TestTree
tests =
  testGroup
    "old backups"
    [ testCase "both formats give the same backup" $ do
        first <- Bytes.readFile "test/data/first.edn" >>= converted
        second <- Bytes.readFile "test/data/second.json" >>= converted
        first.ledger @?= second.ledger
        first.goals @?= second.goals
    , testCase "everything is kept" $ do
        backup <- Bytes.readFile "test/data/first.edn" >>= converted
        backup.skipped @?= 1
        checkLedger backup.ledger
        checkGoals backup.goals
    , testCase "a draft is left behind, whatever else it misses" $ do
        backup <-
          converted . file $
            [ "lancamentos" .= [draft, object []]
            , "recorrentesTemplates" .= [object ["valor" .= Number 0, "tipo" .= expense, "dia" .= String ""]]
            , "historicoArquivos" .= [closing [draft]]
            ]
        backup.skipped @?= 4
    , testCase "a row that makes no sense refuses the file, and is named" $
        refusal
          ( file
              [ "lancamentos" .= [entryWith ["data" .= String "ontem"]]
              , "recorrentesTemplates" .= [object ["valor" .= String "x"]]
              , "metas" .= [object ["valorAlvo" .= Number (-1)]]
              , "orcamentosPorMes" .= object ["abril" .= object []]
              ]
          )
          @?= InvalidRows ["lancamentos[0]", "recorrentes-templates[0]", "metas[0]", "orcamentos-por-mes.abril"]
    , testCase "an entry of another month is not in a closing" $
        refusal (file ["historicoArquivos" .= [closing [entryWith ["data" .= String "2026-05-01"]]]])
          @?= InvalidRows ["historico-arquivos[0].lancamentos[0]"]
    , testCase "a category keeps a name that became built in later" $ do
        backup <-
          converted (file ["customCategorias" .= [object ["id" .= identifier, "label" .= String "Salário"]]])
        map (./ "label") (items "categories" backup.ledger) @?= [String "Salário"]
    , testCase "the code of a category that became built in later is itself" $ do
        backup <- converted (file ["lancamentos" .= [entryWith ["categoria" .= String "mercado"]]])
        map (./ "category") (items "transactions" backup.ledger) @?= [String "mercado"]
        items "categories" backup.ledger @?= []
    , testCase "a category has one budget in a month" $ do
        backup <-
          converted . file $
            [ "orcamentosPorMes"
                .= object
                  [ "2026-05" .= object ["moradia" .= Number 10]
                  , "2026-04"
                      .= object
                        ["viagens" .= Number 100, "brindes" .= Number 50.5, "outro" .= Number 1, "alimentacao" .= Number 7]
                  ]
            ]
        [ (budget ./ "month", budget ./ "category", budget ./ "limit_cents")
          | budget <- items "budgets" backup.goals
          ]
          @?= [ (String "2026-04", String "alimentacao", Number 700)
              , (String "2026-04", String "outro", Number 15_150)
              , (String "2026-05", String "moradia", Number 1_000)
              ]
    , testCase "a long description also goes to the note, when it fits" $ do
        let long = Text.replicate 300 "d"
        noteOf long "x" (long <> "\nx")
        noteOf long (Text.replicate 1_000 "n") (Text.replicate 1_000 "n")
        noteOf "a" (Text.replicate 1_001 "ç") (Text.replicate 1_000 "ç")
    , testCase "a purchase with more parts than the ledger keeps is a common entry" $ do
        countOf 2_147_483_647 (Number 2_147_483_647)
        countOf 2_147_483_648 Null
    , testCase "a file saved again by an editor" $ do
        backup <- converted ("\xEF\xBB\xBF" <> file [])
        backup.skipped @?= 0
    , testGroup
        "other files"
        [testCase (show (Bytes.take 20 content)) (refusal content @?= NotLegacy) | content <- otherFiles]
    , testProperty "an entry with anything in it refuses the file, or becomes complete" wholeOrRefused
    ]
 where
  draft = object ["valor" .= Number 0, "data" .= String "", "tipo" .= expense]
  closing entries =
    object
      [ "nome" .= String "2026-04"
      , "origem" .= String "fechamento-interno"
      , "lancamentos" .= (entries :: [Value])
      ]
  noteOf :: Text -> Text -> Text -> Assertion
  noteOf description note expected = do
    backup <-
      converted (file ["lancamentos" .= [entryWith ["descricao" .= description, "nota" .= note]]])
    backup.ledger ./ "transactions.0.note" @?= String expected
  countOf count expected = do
    let parts = ["parcelamentoId" .= identifier, "parcelaAtual" .= Number 1, "parcelasTotais" .= Number count]
    backup <- converted (file ["lancamentos" .= [entryWith parts]])
    backup.ledger ./ "transactions.0.installment.count" @?= expected
  otherFiles =
    [ ""
    , "{"
    , "[]"
    , "{}"
    , "{:schema-version 2}"
    , "{\"schemaVersion\": 1}"
    , "{:a"
    , "{:a \"b"
    , "#"
    , "\xFF"
    , Bytes.replicate 9_000 openBracket
    ]
  openBracket = 40

checkLedger :: Value -> Assertion
checkLedger ledger = do
  [(category ./ "label", category ./ "removed") | category <- items "categories" ledger]
    @?= [ (String "Pets", Bool False)
        , (String "lazer (2)", Bool False)
        , (String "Categoria removida", Bool True)
        ]
  [(archive ./ "origin", archive ./ "month") | archive <- items "archives" ledger]
    @?= [(String "fechamento", String "2026-03"), (String "importacao", Null)]
  length (nub (map (./ "id") entries)) @?= 6
  entry "Curso (3/3)" ./ "amount_cents" @?= Number 3_334
  entry "Curso (3/3)" ./ "installment.number" @?= Number 3
  entry "Ração \"premium\"" ./ "category" @?= String ("custom-" <> identifier)
  entry "Aluguel de março" ./ "archive_id" @?= ledger ./ "archives.0.id"
  entry "Esquecido" ./ "archive_id" @?= ledger ./ "archives.0.id"
  entry "Antigo" ./ "archive_id" @?= ledger ./ "archives.1.id"
  entry "Sem descrição" ./ "direction" @?= String "entrada"
  ledger ./ "recurring.0.day" @?= Number 5
  ledger ./ "recurring.0.last_month" @?= String "2026-04"
 where
  entries = items "transactions" ledger
  entry name = fromMaybe Null (lookup (String name) [(one ./ "description", one) | one <- entries])

checkGoals :: Value -> Assertion
checkGoals goals = do
  goals ./ "goals.0.kind" @?= String "divida"
  goals ./ "goals.0.target_cents" @?= Number 100_000
  goals ./ "goals.0.deadline" @?= String "2026-12"
  goals ./ "goals.0.created_on" @?= String "2026-01-01"
  map (./ "limit_cents") (items "budgets" goals) @?= [Number 45_050]

wholeOrRefused :: Property
wholeOrRefused = property $ do
  amount <-
    forAll (Gen.element [Number 1, Number 33.335, Number 1e9, Number (-1), Number 0, String "x", Null])
  day <- forAll (Gen.text (Range.linear 0 12) (Gen.element (['0' .. '9'] <> "-T")))
  description <- forAll (Gen.text (Range.linear 0 210) Gen.unicode)
  let row = entryWith ["valor" .= amount, "data" .= oneOf day, "descricao" .= description]
      result = (.ledger) <$> convert seed today (file ["lancamentos" .= [row]])
  annotateShow result
  assert (either (const True) (all isWhole . items "transactions") result)
 where
  -- Most random texts are no day at all.
  oneOf day = if Text.length day > 6 then "2026-04-01" else day
  isWhole entry =
    isPositive (entry ./ "amount_cents")
      && entry ./ "description" /= String ""
      && entry ./ "date" /= Null
  isPositive = \case
    Number number -> number > 0
    _ -> False

-- | A file of the second application with some parts, and the others empty.
file :: [(Json.Key, Value)] -> ByteString
file parts = LazyBytes.toStrict (Json.encode (Object (KeyMap.union (KeyMap.fromList parts) empty)))
 where
  empty =
    KeyMap.fromList
      ( [("schemaVersion", Number 1), ("orcamentosPorMes", object [])]
          <> [ (name, toJSON ([] :: [Value]))
             | name <- ["lancamentos", "historicoArquivos", "recorrentesTemplates", "customCategorias", "metas"]
             ]
      )

-- | An entry with some fields in place of the common ones.
entryWith :: [(Json.Key, Value)] -> Value
entryWith changes = Object (KeyMap.union (KeyMap.fromList changes) common)
 where
  common =
    KeyMap.fromList
      [("descricao", String "a"), ("valor", Number 1), ("data", String "2026-04-01"), ("tipo", expense)]

expense :: Value
expense = String "saida"

identifier :: Text
identifier = "1b2c3d4e-0000-4000-8000-000000000001"

items :: Text -> Value -> [Value]
items name value = case value ./ name of
  Array values -> toList values
  _ -> []

converted :: ByteString -> IO Converted
converted content = either (assertFailure . show) pure (convert seed today content)

refusal :: ByteString -> Rejection
refusal = fromLeft (InvalidRows ["it was accepted"]) . convert seed today

seed :: UUID
seed = Uuid.fromWords64 1 2

today :: Date
today = fromMaybe (error "a date of the tests") (Calendar.parseDate "2026-04-15")
