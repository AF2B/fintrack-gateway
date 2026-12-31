-- | What the services restore, in the form that a converted file fills.
module FinTrack.Gateway.Legacy.Format
  ( CategoryItem (..)
  , ArchiveItem (..)
  , Entry (..)
  , Installment (..)
  , Recurring (..)
  , Goal (..)
  , Budget (..)
  , ledgerPart
  , goalsPart
  )
where

import Data.Aeson (ToJSON (..), Value, object, (.=))
import Data.Text (Text)
import Data.UUID.Types (UUID)
import FinTrack.Calendar (Date, Month)
import FinTrack.Category (Category)
import FinTrack.Direction (Direction)
import FinTrack.Money (Cents)

-- | A category that the person created.
data CategoryItem = CategoryItem
  { category :: Category
  , label :: Text
  , icon :: Text
  , isRemoved :: Bool
  }

instance ToJSON CategoryItem where
  toJSON item =
    object
      [ "id" .= item.category
      , "label" .= item.label
      , "icon" .= item.icon
      , "removed" .= item.isRemoved
      ]

-- | A group of entries that are out of the open month.
data ArchiveItem = ArchiveItem
  { identifier :: UUID
  , name :: Text
  , closedMonth :: Maybe Month
  -- ^ nothing when the entries came from a file
  , registeredOn :: Date
  }

instance ToJSON ArchiveItem where
  toJSON archive =
    object
      [ "id" .= archive.identifier
      , "name" .= archive.name
      , "origin" .= maybe ("importacao" :: Text) (const "fechamento") archive.closedMonth
      , "month" .= archive.closedMonth
      , "registered_on" .= archive.registeredOn
      ]

-- | Money that came in or went out.
data Entry = Entry
  { identifier :: Maybe UUID
  , description :: Text
  , category :: Category
  , direction :: Direction
  , amount :: Cents
  , date :: Date
  , note :: Text
  , installment :: Maybe Installment
  , archive :: Maybe UUID
  }

instance ToJSON Entry where
  toJSON entry =
    object
      [ "id" .= entry.identifier
      , "description" .= entry.description
      , "category" .= entry.category
      , "direction" .= entry.direction
      , "amount_cents" .= entry.amount
      , "date" .= entry.date
      , "note" .= entry.note
      , "installment" .= entry.installment
      , "archive_id" .= entry.archive
      ]

-- | The place of an entry in a purchase paid in parts.
data Installment = Installment
  { plan :: UUID
  , number :: Int
  , count :: Int
  }

instance ToJSON Installment where
  toJSON part = object ["plan_id" .= part.plan, "number" .= part.number, "count" .= part.count]

-- | An entry that comes back every month.
data Recurring = Recurring
  { identifier :: UUID
  , description :: Text
  , category :: Category
  , direction :: Direction
  , amount :: Cents
  , note :: Text
  , day :: Int
  , lastMonth :: Maybe Month
  }

instance ToJSON Recurring where
  toJSON recurring =
    object
      [ "id" .= recurring.identifier
      , "description" .= recurring.description
      , "category" .= recurring.category
      , "direction" .= recurring.direction
      , "amount_cents" .= recurring.amount
      , "note" .= recurring.note
      , "day" .= recurring.day
      , "last_month" .= recurring.lastMonth
      ]

-- | Something that the person saves for.
data Goal = Goal
  { identifier :: UUID
  , name :: Text
  , kind :: Text
  , target :: Cents
  , saved :: Cents
  , monthly :: Cents
  , deadline :: Maybe Month
  , createdOn :: Date
  }

instance ToJSON Goal where
  toJSON goal =
    object
      [ "id" .= goal.identifier
      , "name" .= goal.name
      , "kind" .= goal.kind
      , "target_cents" .= goal.target
      , "saved_cents" .= goal.saved
      , "monthly_cents" .= goal.monthly
      , "deadline" .= goal.deadline
      , "created_on" .= goal.createdOn
      ]

-- | The most that a category should spend in a month.
data Budget = Budget
  { month :: Month
  , category :: Category
  , limit :: Cents
  }

instance ToJSON Budget where
  toJSON budget = object ["month" .= budget.month, "category" .= budget.category, "limit_cents" .= budget.limit]

-- | The part of the ledger.
ledgerPart :: [CategoryItem] -> [Recurring] -> [ArchiveItem] -> [Entry] -> Value
ledgerPart categories recurring archives transactions =
  object
    [ "categories" .= categories
    , "recurring" .= recurring
    , "archives" .= archives
    , "transactions" .= transactions
    ]

-- | The part of the goals. The old applications only recorded what was saved, and not each
-- contribution.
goalsPart :: [Goal] -> [Budget] -> Value
goalsPart goals budgets =
  object ["goals" .= goals, "contributions" .= ([] :: [Value]), "budgets" .= budgets]
