(ns fintrack.gateway.legacy
  "Converts the backups of the two applications that came before the platform
   and kept everything in the browser to what the services restore.

   The conversion goes through the file once, and what it needs to know about
   the rows before is a map, the progress: see `start`. Each converter takes it,
   with the place of a row in the file and the row, and returns it with what the
   row turned into: a map, ::draft or ::invalid."
  (:require
   [borba.railway :as railway]
   [fintrack.calendar :as calendar]
   [fintrack.category :as category]
   [fintrack.direction :as direction]
   [fintrack.gateway.legacy.value :as value]
   [fintrack.identifier :as identifier]
   [fintrack.money :as money]
   [fintrack.text :as text]))

(set! *warn-on-reflection* true)

;; Fields

(defn- at-most
  "Returns the start of a text, without cutting a letter that takes two places."
  [^String written limit]
  (if (<= (.codePointCount written 0 (.length written)) (long limit))
    written
    (subs written 0 (.offsetByCodePoints written 0 (int limit)))))

(defn- length
  [^String written]
  (.codePointCount written 0 (.length written)))

(defn- text-in
  "Returns the text of a field, which is empty when the field is absent."
  [row field]
  (let [written (get row field)]
    (if (string? written) written "")))

(defn- items-in
  [row field]
  (let [items (get row field)]
    (if (vector? items) items [])))

(defn- fields-of
  [row]
  (if (map? row) row {}))

(defn- amount-of
  "Reads a number of reais, or returns nil. An absent one is zero."
  [written]
  (let [amount (cond
                 (nil? written)    0
                 (string? written) (money/parse-decimal written)
                 :else             :invalid)]
    (when (and (int? amount) (not (neg? amount)))
      amount)))

(defn- amount-in
  [row field]
  (amount-of (get row field)))

(defn- start-of
  [row
   field
   form]
  (text/at-most (text-in row field) (count form)))

(defn- date-in
  "Reads the day at the start of a text, which may also have the hour."
  [row field]
  (calendar/parse-date (start-of row field "2026-04-15")))

(defn- month-in
  "Reads the month at the start of a text."
  [row field]
  (calendar/parse-month (start-of row field "2026-04")))

(defn- whole-in
  [row field]
  (let [written (text-in row field)]
    (when (re-matches #"[+-]?[0-9]{1,18}" written)
      (parse-long written))))

(defn- identifier-in
  [row field]
  (let [id (identifier/parse (text-in row field))]
    (when (not= identifier/nobody id)
      id)))

(defn- direction-in
  [row]
  (direction/parse (text-in row "tipo")))

(defn- draft?
  [row]
  (= 0 (amount-in row "valor")))

;; The progress

(def ^:private first-categories
  "The ones that the old applications had. The others came later: in an old
   file, their name belongs to a category that the person created, and it stays
   as it was."
  #{"moradia" "alimentacao" "transporte" "saude" "educacao" "lazer" "assinatura"
    "outro"})

(defn- start
  "Returns the progress before the first row:
   - :seed makes the identifiers of what has none, and :created counts them
   - :categories has the codes, by old identifier and by label in lower case
   - :labels has the ones in use, in lower case
   - :removed has the categories that a row still uses and the person deleted
   - :archive-names, :identifiers and :installments have the ones in use
   - :closings has the archive of each closed month
   - :refused has the places of what makes no sense
   - :drafts counts the rows that never had an amount"
  [seed]
  (let [known (filter (comp first-categories :id) category/builtins)]
    {:seed          seed
     :created       0
     :categories    (into {}
                          (mapcat (fn [{:keys [id label]}]
                                    [[id id] [(text/lower label) id]]))
                          known)
     :labels        (into #{} (map (comp text/lower :label)) known)
     :removed       []
     :archive-names #{}
     :closings      {}
     :identifiers   #{}
     :installments  #{}
     :refused       []
     :drafts        0}))

(defn- settle
  "Returns the progress with what is known about a row that is not kept."
  [progress
   place
   found]
  (cond
    (= ::draft found)   (update progress :drafts inc)
    (= ::invalid found) (update progress :refused conj place)
    :else               progress))

(defn- kept?
  [found]
  (not (or (= ::draft found) (= ::invalid found))))

(defn- each-row
  "Converts the rows of a list, and returns the progress and what was kept.
   - place: the place of the list, such as lancamentos"
  [progress
   place
   convert
   rows]
  (reduce (fn [[before kept] [index row]]
            (let [row-place     (str place "[" index "]")
                  [after found] (convert before row-place row)]
              [(settle after row-place found)
               (if (kept? found) (conj kept found) kept)]))
          [progress []]
          (map-indexed vector rows)))

(defn- free-identifier
  "Keeps an identifier when it is still free, or makes another one. Returns the
   progress and the identifier."
  [progress wanted]
  (let [{:keys [seed created identifiers]} progress]
    (if (and wanted (not (identifiers wanted)))
      [(update progress :identifiers conj wanted) wanted]
      (let [number (inc created)
            made   (identifier/named seed number)]
        [(-> progress
             (assoc :created number)
             (update :identifiers conj made))
         made]))))

;; Categories

(def ^:private usual-icon "🏷️")
(def ^:private max-icon 16)
(def ^:private max-label 40)
(def ^:private custom-prefix "custom-")

(defn- free-label
  "Numbers a label that is already taken: the old applications accepted it
   twice."
  [labels label]
  (let [numbered (fn [number]
                   (let [suffix (str " (" number ")")]
                     (str (at-most label (- max-label (count suffix)))
                          suffix)))]
    (->> (cons (at-most label max-label) (map numbered (iterate inc 2)))
         (remove (comp labels text/lower))
         first)))

(defn- convert-category
  [progress
   _place
   row]
  (let [old-id (text-in row "id")
        label  (text/strip (text-in row "label"))
        icon   (text/strip (text-in row "icon"))]
    (if (or (= "" old-id) (= "" label))
      [progress ::invalid]
      (let [[after id] (free-identifier progress (identifier-in row "id"))
            code       (category/custom id)
            free       (free-label (:labels after) label)]
        [(-> after
             (update :labels conj (text/lower free))
             (update :categories
                     (fn [categories]
                       (merge {(text/lower label) code}
                              (assoc categories
                                     (str custom-prefix old-id)
                                     code)))))
         {:id       code
          :label    free
          :icon     (if (<= 1 (length icon) max-icon) icon usual-icon)
          :removed? false}]))))

(defn- category-of
  "Finds a category by identifier or label. One that the person deleted comes
   back as removed, so its entries stay together. Returns the progress and the
   code."
  [progress old]
  (let [{:keys [categories]} progress
        known (or (categories old) (categories (text/lower old)))
        code  (category/parse old)]
    (cond
      known
      [progress known]

      (and code (category/custom-id code))
      [(-> progress
           (assoc-in [:categories old] code)
           (update :removed conj {:id       code
                                  :label    "Categoria removida"
                                  :icon     usual-icon
                                  :removed? true}))
       code]

      :else
      [progress (or code category/other)])))

;; Entries

(def ^:private max-description 200)
(def ^:private max-note 1000)

(def ^:private max-installments
  "What the ledger keeps."
  Integer/MAX_VALUE)

(defn- describe
  "Returns the :description and the :note of a row. A description that is too
   long also goes whole to the note, when both fit there."
  [row]
  (let [full  (text/strip (text-in row "descricao"))
        note  (at-most (text/strip (text-in row "nota")) max-note)
        both  (text/strip (str full "\n" note))
        long? (> (length full) max-description)]
    {:description (if (= "" full)
                    "Sem descrição"
                    (at-most full max-description))
     :note        (if (and long? (<= (length both) max-note)) both note)}))

(defn- installment-of
  "Returns the place of an entry in a purchase paid in parts, or nil."
  [row]
  (let [plan   (identifier-in row "parcelamento-id")
        number (whole-in row "parcela-atual")
        total  (whole-in row "parcelas-totais")]
    (when (and plan number total (<= 1 number total max-installments))
      {:plan-id plan :number number :count total})))

(defn- convert-entry
  [progress
   _place
   row]
  (let [amount    (amount-in row "valor")
        date      (date-in row "data")
        direction (direction-in row)]
    (cond
      (draft? row)
      [progress ::draft]

      (and amount date direction)
      (let [[after code] (category-of progress (text-in row "categoria"))]
        [after
         (merge (describe row)
                {:id           (identifier-in row "id")
                 :category     code
                 :direction    direction
                 :amount-cents amount
                 :date         date
                 :installment  (installment-of row)
                 :archive-id   nil})])

      :else
      [progress ::invalid])))

(defn- keep-entry
  "Gives an entry its archive, and an identifier and a part of a purchase that
   no other one has."
  [progress
   entry
   archive-id]
  (let [[after id]  (free-identifier progress (:id entry))
        installment (:installment entry)
        part        (select-keys installment [:plan-id :number])
        mine?       (and installment (not ((:installments after) part)))]
    [(cond-> after
       mine? (update :installments conj part))
     (assoc entry
            :id          id
            :archive-id  archive-id
            :installment (when mine? installment))]))

(defn- convert-open-entry
  "Converts an entry that is not in the history. One typed after its month was
   closed joins the closing: a closed month has no open entry."
  [progress
   place
   row]
  (let [[after entry] (convert-entry progress place row)]
    (if (kept? entry)
      (keep-entry after
                  entry
                  (get (:closings after) (calendar/month-of (:date entry))))
      [after entry])))

(defn- archived-entry-converter
  "Returns the converter of the entries of an archive. A closed month only holds
   its own."
  [archive]
  (let [{:keys [id month]} archive]
    (fn [progress place row]
      (let [[after entry] (convert-entry progress place row)]
        (cond
          (not (kept? entry))
          [after entry]

          (or (nil? month) (= month (calendar/month-of (:date entry))))
          (keep-entry after entry id)

          :else
          [after ::invalid])))))

(defn- archive-converter
  "Returns the converter of the archives, which gives each :archive and its
   :entries."
  [today]
  (fn [progress place row]
    (let [archive-name (text/strip (text-in row "nome"))
          closing?     (= "fechamento-interno" (text-in row "origem"))]
      (if (or (= "" archive-name)
              (contains? (:archive-names progress) archive-name))
        [progress ::invalid]
        (let [[named id] (free-identifier progress nil)
              written    (when closing? (month-in row "nome"))
              month      (when-not (contains? (:closings named) written)
                           written)
              archive    {:id            id
                          :name          archive-name
                          :origin        (if month "fechamento" "importacao")
                          :month         month
                          :registered-on (or (date-in row "importado-em")
                                             today)}
              [after entries]
              (each-row (cond-> (update named :archive-names conj archive-name)
                          month (assoc-in [:closings month] id))
                        (str place ".lancamentos")
                        (archived-entry-converter archive)
                        (items-in row "lancamentos"))]
          [after {:archive archive :entries entries}])))))

(defn- convert-recurring
  [progress
   _place
   row]
  (let [amount    (amount-in row "valor")
        direction (direction-in row)
        day       (whole-in row "dia")]
    (cond
      (draft? row)
      [progress ::draft]

      (and amount direction day)
      (let [[known code] (category-of progress (text-in row "categoria"))
            [after id]   (free-identifier known (identifier-in row "id"))]
        [after
         (merge (describe row)
                {:id           id
                 :category     code
                 :direction    direction
                 :amount-cents amount
                 :day          (max 1 (min 31 day))
                 :last-month   (month-in row "ultimo-mes")})])

      :else
      [progress ::invalid])))

;; Goals

(def ^:private max-goal-name 100)
(def ^:private goal-kinds #{"reserva" "compra" "divida" "investimento"})

(defn- goal-converter
  [today]
  (fn [progress _place row]
    (let [target    (amount-in row "valor-alvo")
          saved     (amount-in row "saldo-atual")
          monthly   (amount-in row "aporte-mensal")
          goal-name (text/strip (text-in row "nome"))]
      (cond
        (not (and target saved monthly))
        [progress ::invalid]

        (zero? target)
        [progress ::draft]

        :else
        (let [[after id] (free-identifier progress (identifier-in row "id"))]
          [after
           {:id            id
            :name          (if (= "" goal-name)
                             "Meta sem nome"
                             (at-most goal-name max-goal-name))
            :kind          (get goal-kinds (text-in row "tipo") "reserva")
            :target-cents  target
            :saved-cents   (min saved target)
            :monthly-cents monthly
            :deadline      (month-in row "prazo")
            :created-on    (or (date-in row "criada-em") today)}])))))

(defn- add-limit
  "Adds the limit of a category to the ones of a month. The ones of unknown
   categories add up, since a category has one budget in a month."
  [place]
  (fn [[progress limits] [old written]]
    (let [amount (amount-of written)]
      (cond
        (nil? amount)
        [(settle progress (str place "." old) ::invalid) limits]

        ;; Both applications read zero as no budget.
        (zero? amount)
        [progress limits]

        :else
        (let [[after code] (category-of progress old)]
          [after (update limits code (fnil + 0) amount)])))))

(defn- convert-budgets
  "Returns the progress and the budgets of every month."
  [progress months]
  (reduce (fn [[before budgets] [month-name limits]]
            (let [place (str "orcamentos-por-mes." month-name)]
              (if-let [month (calendar/parse-month month-name)]
                (let [[after found] (reduce (add-limit place)
                                            [before (sorted-map)]
                                            (sort-by key (fields-of limits)))]
                  [after
                   (into budgets
                         (map (fn [[code amount]]
                                {:month       month
                                 :category    code
                                 :limit-cents amount}))
                         found)])
                [(settle before place ::invalid) budgets])))
          [progress []]
          (sort-by key (fields-of months))))

;; The file

(def ^:private only-version "1")

(def ^:private lists
  ["lancamentos" "historico-arquivos" "recorrentes-templates"
   "custom-categorias" "metas"])

(defn- legacy?
  "Tells whether a file is what it seems."
  [root]
  (and (map? root)
       (= only-version (get root "schema-version"))
       (map? (get root "orcamentos-por-mes"))
       (every? #(vector? (get root %)) lists)))

(defn- convert-all
  "Follows the order of the links: an entry needs its category and its archive."
  [progress
   today
   root]
  (let [rows (fn [before list-name convert]
               (each-row before list-name convert (get root list-name)))

        [progress custom]    (rows progress
                                   "custom-categorias"
                                   convert-category)
        [progress archived]  (rows progress
                                   "historico-arquivos"
                                   (archive-converter today))
        [progress open]      (rows progress "lancamentos" convert-open-entry)
        [progress recurring] (rows progress
                                   "recorrentes-templates"
                                   convert-recurring)
        [progress goals]     (rows progress "metas" (goal-converter today))
        [progress budgets]   (convert-budgets progress
                                              (get root "orcamentos-por-mes"))]
    {:refused (:refused progress)
     :drafts  (:drafts progress)
     :ledger  {:categories   (into custom (:removed progress))
               :recurring    recurring
               :archives     (mapv :archive archived)
               :transactions (into (into [] (mapcat :entries) archived) open)}
     ;; The old applications only recorded what was saved, and not each
     ;; contribution.
     :goals   {:goals goals :contributions [] :budgets budgets}}))

(defn convert
  "Converts an old backup to what the :ledger and the :goals restore, with how
   many :drafts, which never had an amount, were left behind. Everything with an
   amount is kept, and a row with an amount that makes no sense refuses the
   whole file: the failure is :invalid-rows, with their :places. For any other
   file it is :not-legacy.
   - seed: a UUID that makes the identifiers of what has none: a new one for
     each file
   - today: the day, for what has no date
   - file: the bytes of the file"
  [seed
   today
   file]
  (let [root (value/parse file)]
    (if (legacy? root)
      (let [{:keys [refused] :as converted}
            (convert-all (start seed) today root)]
        (if (seq refused)
          (railway/failure :invalid-rows {:places refused})
          (railway/right (dissoc converted :refused))))
      (railway/failure :not-legacy))))
