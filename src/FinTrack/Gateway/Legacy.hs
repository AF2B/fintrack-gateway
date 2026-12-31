-- | Reads the backups of the two applications that came before the platform and kept
-- everything in the browser. The first one wrote EDN and the second one JSON, with the
-- same content.
module FinTrack.Gateway.Legacy
  ( Converted (..)
  , Rejection (..)
  , convert
  )
where

import Control.Applicative ((<|>))
import Control.Monad (zipWithM)
import Control.Monad.State.Strict (State, gets, modify', runState, state)
import Data.Aeson (Value)
import Data.Aeson qualified as Json
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.Foldable (traverse_)
import Data.List (find)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.Encoding (decodeUtf8', encodeUtf8)
import Data.Text.Read qualified as Read
import Data.UUID.Types (UUID)
import Data.UUID.Types qualified as Uuid
import Data.UUID.V5 qualified as Uuid
import FinTrack.Calendar (Date, Month)
import FinTrack.Calendar qualified as Calendar
import FinTrack.Category (Builtin (..), Category (..), Info (..), infoOf)
import FinTrack.Category qualified as Category
import FinTrack.Direction (Direction)
import FinTrack.Direction qualified as Direction
import FinTrack.Gateway.Legacy.Edn qualified as Edn
import FinTrack.Gateway.Legacy.Format
import FinTrack.Gateway.Legacy.Value
import FinTrack.Money (Cents)
import FinTrack.Money qualified as Money

-- | An old backup in the current format.
data Converted = Converted
  { ledger :: Value
  , goals :: Value
  , skipped :: Int
  -- ^ the drafts left behind: rows that never had an amount
  }

-- | Why a file was not converted.
data Rejection
  = -- | No old application wrote it.
    NotLegacy
  | -- | The places of the rows that make no sense.
    InvalidRows [Text]
  deriving stock (Eq, Show)

-- | Converts an old backup. Everything with an amount is kept, and a row with an amount
-- that makes no sense refuses the whole file.
convert
  :: UUID
  -- ^ makes the identifiers of what has none: a new one for each file
  -> Date
  -- ^ today, for what has no date
  -> ByteString
  -> Either Rejection Converted
convert seed today content = do
  root <- maybe (Left NotLegacy) Right (readOld content)
  let ((ledger, goals), end) = runState (convertAll today root) (startWith seed)
  if null end.refused
    then Right Converted{ledger, goals, skipped = end.drafts}
    else Left (InvalidRows (reverse end.refused))

-- | Reads either format, and checks that the file is what it seems.
readOld :: ByteString -> Maybe Old
readOld content = do
  root <-
    maybe
      (either (const Nothing) Edn.parse (decodeUtf8' plain))
      (Just . fromJson)
      (Json.decodeStrict plain)
  if isLegacy root then Just root else Nothing
 where
  -- Some editors start a file with a mark.
  plain = fromMaybe content (Bytes.stripPrefix (encodeUtf8 "\xFEFF") content)
  isLegacy root =
    textOf (field "schema-version" root) == onlyVersion
      && isObject (field "orcamentos-por-mes" root)
      && all (\name -> isList (field name root)) lists
  isList = \case
    Items _ -> True
    _ -> False
  isObject = \case
    Fields _ -> True
    _ -> False
  onlyVersion = "1"
  lists = ["lancamentos", "historico-arquivos", "recorrentes-templates", "custom-categorias", "metas"]

-- | What the conversion of a row needs to know about the ones before it.
data Progress = Progress
  { seed :: UUID
  , created :: Int
  -- ^ how many identifiers were made
  , categories :: Map Text Category
  -- ^ by old identifier, and by label in lower case
  , labels :: Set Text
  -- ^ in lower case
  , removed :: [CategoryItem]
  -- ^ categories that a row still uses, the last one first
  , archiveNames :: Set Text
  , closings :: Map Month UUID
  , identifiers :: Set UUID
  , installments :: Set (UUID, Int)
  -- ^ only one entry has each part of a purchase
  , refused :: [Text]
  -- ^ places of what makes no sense, the last one first
  , drafts :: Int
  }

type Converter = State Progress

startWith :: UUID -> Progress
startWith seed =
  Progress
    { seed
    , created = 0
    , categories =
        Map.fromList
          ( concat
              [ [(Category.code info.category, info.category), (Text.toLower info.label, info.category)]
              | info <- known
              ]
          )
    , labels = Set.fromList [Text.toLower info.label | info <- known]
    , removed = []
    , archiveNames = Set.empty
    , closings = Map.empty
    , identifiers = Set.empty
    , installments = Set.empty
    , refused = []
    , drafts = 0
    }
 where
  -- The others came later. In an old file, their name belongs to a category that the
  -- person created, and it stays as it was.
  known = map infoOf [Housing, Food, Transport, Health, Education, Leisure, Subscription, Other]

-- | Follows the order of the links: an entry needs its category and its archive.
convertAll :: Date -> Old -> Converter (Value, Value)
convertAll today root = do
  custom <- eachIn "custom-categorias" convertCategory
  archived <- eachIn "historico-arquivos" (convertArchive today)
  open <- eachIn "lancamentos" (const convertOpenEntry)
  recurring <- eachIn "recorrentes-templates" (const convertRecurring)
  goals <- eachIn "metas" (const (convertGoal today))
  budgets <- convertBudgets (field "orcamentos-por-mes" root)
  removed <- gets (reverse . (.removed))
  pure
    ( ledgerPart (custom <> removed) recurring (map fst archived) (concatMap snd archived <> open)
    , goalsPart goals budgets
    )
 where
  eachIn :: Text -> (Text -> Old -> Converter (Row a)) -> Converter [a]
  eachIn name read' = eachRow name read' (itemsOf (field name root))

-- | What a row turned into.
data Row a
  = Kept a
  | -- | It never had an amount. Whatever else it misses, it does not refuse the file.
    Draft
  | Invalid

-- | Converts the rows of a list, and records the ones that are not kept.
eachRow
  :: Text
  -- ^ the place of the list, such as @lancamentos@
  -> (Text -> Old -> Converter (Row a))
  -- ^ converts the row that is in a place
  -> [Old]
  -> Converter [a]
eachRow list read' = fmap catMaybes . zipWithM row [0 :: Int ..]
 where
  row index item = read' place item >>= settle place
   where
    place = list <> "[" <> Text.show index <> "]"

settle :: Text -> Row a -> Converter (Maybe a)
settle place = \case
  Kept kept -> pure (Just kept)
  Draft -> Nothing <$ modify' (\progress -> progress{drafts = progress.drafts + 1})
  Invalid -> Nothing <$ modify' (\progress -> progress{refused = place : progress.refused})

convertCategory :: Text -> Old -> Converter (Row CategoryItem)
convertCategory _ item
  | Text.null oldIdentifier || Text.null label = pure Invalid
  | otherwise = do
      category <- Custom <$> freeIdentifier (identifierIn "id" item)
      free <- freeLabel label
      modify' $ \progress ->
        progress
          { categories =
              Map.insertWith (\_ first -> first) (Text.toLower label) category $
                Map.insert ("custom-" <> oldIdentifier) category progress.categories
          }
      pure (Kept CategoryItem{category, label = free, icon, isRemoved = False})
 where
  oldIdentifier = textOf (field "id" item)
  label = Text.strip (textOf (field "label" item))
  icon = case Text.strip (textOf (field "icon" item)) of
    known | not (Text.null known) && Text.length known <= maximumIcon -> known
    _ -> defaultIcon
  maximumIcon = 16

defaultIcon :: Text
defaultIcon = "🏷️"

-- | Numbers a label that is already taken: the old applications accepted it twice.
freeLabel :: Text -> Converter Text
freeLabel label = do
  labels <- gets (.labels)
  let free = fromMaybe label (find (\option -> Text.toLower option `Set.notMember` labels) options)
  free <$ modify' (\progress -> progress{labels = Set.insert (Text.toLower free) progress.labels})
 where
  options = Text.take maximumLabel label : map numbered [2 :: Int ..]
  numbered number = Text.take (maximumLabel - Text.length suffix) label <> suffix
   where
    suffix = " (" <> Text.show number <> ")"
  maximumLabel = 40

convertArchive :: Date -> Text -> Old -> Converter (Row (ArchiveItem, [Entry]))
convertArchive today place item = do
  isRepeated <- gets (Set.member name . (.archiveNames))
  if Text.null name || isRepeated
    then pure Invalid
    else do
      identifier <- freeIdentifier Nothing
      closings <- gets (.closings)
      let closedMonth = if isClosing then find (`Map.notMember` closings) (monthIn "nome" item) else Nothing
          archive =
            ArchiveItem
              { identifier
              , name
              , closedMonth
              , registeredOn = fromMaybe today (dateIn "importado-em" item)
              }
      modify' $ \progress ->
        progress
          { archiveNames = Set.insert name progress.archiveNames
          , closings = maybe id (`Map.insert` identifier) closedMonth progress.closings
          }
      entries <-
        eachRow
          (place <> ".lancamentos")
          (const (convertArchivedEntry archive))
          (itemsOf (field "lancamentos" item))
      pure (Kept (archive, entries))
 where
  name = Text.strip (textOf (field "nome" item))
  isClosing = textOf (field "origem" item) == "fechamento-interno"

convertArchivedEntry :: ArchiveItem -> Old -> Converter (Row Entry)
convertArchivedEntry archive item =
  convertEntry item >>= \case
    Kept entry
      | belongs entry -> Kept <$> keep entry{archive = Just archive.identifier}
      | otherwise -> pure Invalid
    other -> pure other
 where
  -- A closed month only holds its own entries.
  belongs entry = maybe True (== Calendar.monthOf entry.date) archive.closedMonth

-- | Converts an entry that is not in the history. One typed after its month was closed joins
-- the closing: a closed month has no open entry.
convertOpenEntry :: Old -> Converter (Row Entry)
convertOpenEntry item =
  convertEntry item >>= \case
    Kept entry -> do
      archive <- gets (Map.lookup (Calendar.monthOf entry.date) . (.closings))
      Kept <$> keep entry{archive}
    other -> pure other

convertEntry :: Old -> Converter (Row Entry)
convertEntry item
  | isDraft item = pure Draft
  | otherwise = case (,,) <$> amountIn "valor" item <*> dateIn "data" item <*> directionIn item of
      Nothing -> pure Invalid
      Just (amount, date, direction) -> do
        category <- categoryOf (textOf (field "categoria" item))
        pure $
          Kept
            Entry
              { identifier = identifierIn "id" item
              , description
              , category
              , direction
              , amount
              , date
              , note
              , installment = installmentOf item
              , archive = Nothing
              }
 where
  (description, note) = describe item

-- | Gives an entry an identifier and a part of a purchase that no other one has.
keep :: Entry -> Converter Entry
keep entry = do
  identifier <- freeIdentifier entry.identifier
  taken <- gets (.installments)
  let installment = find (\part -> (part.plan, part.number) `Set.notMember` taken) entry.installment
  traverse_
    ( \part ->
        modify'
          (\progress -> progress{installments = Set.insert (part.plan, part.number) progress.installments})
    )
    installment
  pure (entry :: Entry){identifier = Just identifier, installment}

convertRecurring :: Old -> Converter (Row Recurring)
convertRecurring item
  | isDraft item = pure Draft
  | otherwise = case (,,) <$> amountIn "valor" item <*> directionIn item <*> wholeIn "dia" item of
      Nothing -> pure Invalid
      Just (amount, direction, day) -> do
        category <- categoryOf (textOf (field "categoria" item))
        identifier <- freeIdentifier (identifierIn "id" item)
        pure $
          Kept
            Recurring
              { identifier
              , description
              , category
              , direction
              , amount
              , note
              , day = max firstDay (min lastDay day)
              , lastMonth = monthIn "ultimo-mes" item
              }
 where
  (description, note) = describe item
  firstDay = 1
  lastDay = 31

convertGoal :: Date -> Old -> Converter (Row Goal)
convertGoal today item = case (,,)
  <$> amountIn "valor-alvo" item
  <*> amountIn "saldo-atual" item
  <*> amountIn "aporte-mensal" item of
  Nothing -> pure Invalid
  Just (target, saved, monthly)
    | target == Money.zero -> pure Draft
    | otherwise -> do
        identifier <- freeIdentifier (identifierIn "id" item)
        pure $
          Kept
            Goal
              { identifier
              , name = if Text.null name then "Meta sem nome" else name
              , kind = if kind `elem` kinds then kind else "reserva"
              , target
              , saved = min saved target
              , monthly
              , deadline = monthIn "prazo" item
              , createdOn = fromMaybe today (dateIn "criada-em" item)
              }
 where
  name = Text.take maximumName (Text.strip (textOf (field "nome" item)))
  maximumName = 100
  kind = textOf (field "tipo" item)
  kinds = ["reserva", "compra", "divida", "investimento"]

convertBudgets :: Old -> Converter [Budget]
convertBudgets months = concat <$> traverse ofMonth (Map.toAscList (fieldsOf months))
 where
  ofMonth (name, limits) = case Calendar.parseMonth name of
    Nothing -> concat <$> settle place Invalid
    Just month -> do
      amounts <- catMaybes <$> traverse (ofCategory place) (Map.toAscList (fieldsOf limits))
      -- A category has one budget in a month: the ones of unknown categories add up.
      pure
        [ Budget{month, category, limit} | (category, limit) <- Map.toAscList (Map.fromListWith (<>) amounts)
        ]
   where
    place = "orcamentos-por-mes." <> name
  ofCategory place (old, limit) = case amountOf limit of
    Nothing -> settle (place <> "." <> old) Invalid
    Just amount
      | amount == Money.zero -> pure Nothing -- both applications read zero as no budget
      | otherwise -> Just . (,amount) <$> categoryOf old

-- | Finds a category by identifier or label. One that the person deleted comes back as
-- removed, so its entries stay together.
categoryOf :: Text -> Converter Category
categoryOf old = do
  categories <- gets (.categories)
  case (Map.lookup old categories <|> Map.lookup (Text.toLower old) categories, Category.parse old) of
    (Just known, _) -> pure known
    (Nothing, Just category@(Custom _)) -> do
      modify' $ \progress ->
        progress
          { categories = Map.insert old category progress.categories
          , removed =
              CategoryItem{category, label = "Categoria removida", icon = defaultIcon, isRemoved = True}
                : progress.removed
          }
      pure category
    (Nothing, Just builtin) -> pure builtin
    (Nothing, Nothing) -> pure (Builtin Other)

-- | Keeps an identifier when it is still free, or makes another one.
freeIdentifier :: Maybe UUID -> Converter UUID
freeIdentifier wanted = do
  taken <- gets (.identifiers)
  identifier <- maybe newIdentifier pure (find (`Set.notMember` taken) wanted)
  identifier
    <$ modify' (\progress -> progress{identifiers = Set.insert identifier progress.identifiers})

newIdentifier :: Converter UUID
newIdentifier = state $ \progress ->
  let created = progress.created + 1
   in ( Uuid.generateNamed progress.seed (Bytes.unpack (encodeUtf8 (Text.show created)))
      , progress{created}
      )

-- | The description and the note of a row. A description that is too long also goes whole
-- to the note, when both fit there.
describe :: Old -> (Text, Text)
describe item
  | Text.null full = ("Sem descrição", note)
  | Text.length full > maximumDescription && Text.length both <= maximumNote =
      (Text.take maximumDescription full, both)
  | otherwise = (Text.take maximumDescription full, note)
 where
  full = Text.strip (textOf (field "descricao" item))
  note = Text.take maximumNote (Text.strip (textOf (field "nota" item)))
  both = Text.strip (full <> "\n" <> note)
  maximumDescription = 200
  maximumNote = 1000

installmentOf :: Old -> Maybe Installment
installmentOf item = do
  plan <- identifierIn "parcelamento-id" item
  number <- wholeIn "parcela-atual" item
  count <- wholeIn "parcelas-totais" item
  if number >= 1 && number <= count && count <= maximumCount
    then Just Installment{plan, number, count}
    else Nothing
 where
  -- What the ledger keeps.
  maximumCount = 2_147_483_647

isDraft :: Old -> Bool
isDraft item = amountIn "valor" item == Just Money.zero

amountIn :: Text -> Old -> Maybe Cents
amountIn name = amountOf . field name

-- | Reads a number of reais. An absent one is zero.
amountOf :: Old -> Maybe Cents
amountOf = \case
  Absent -> Just Money.zero
  old -> find (>= Money.zero) (Money.parseDecimal (textOf old))

directionIn :: Old -> Maybe Direction
directionIn = Direction.parse . textOf . field "tipo"

-- | Reads the day at the start of a text, which may also have the hour.
dateIn :: Text -> Old -> Maybe Date
dateIn name = Calendar.parseDate . Text.take (Text.length "2006-01-02") . textOf . field name

-- | Reads the month at the start of a text.
monthIn :: Text -> Old -> Maybe Month
monthIn name = Calendar.parseMonth . Text.take (Text.length "2006-01") . textOf . field name

wholeIn :: Text -> Old -> Maybe Int
wholeIn name item = case Read.signed Read.decimal (textOf (field name item)) of
  Right (number, "") | abs number <= toInteger (maxBound :: Int) -> Just (fromInteger number)
  _ -> Nothing

identifierIn :: Text -> Old -> Maybe UUID
identifierIn name item = find (/= Uuid.nil) (Uuid.fromText (textOf (field name item)))
