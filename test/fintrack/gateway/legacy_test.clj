(ns fintrack.gateway.legacy-test
  (:require
   [borba.railway :as railway]
   [clojure.java.io :as io]
   [clojure.string :as str]
   [clojure.test :refer [are deftest is testing]]
   [clojure.test.check.clojure-test :as check]
   [clojure.test.check.generators :as gen]
   [clojure.test.check.properties :as prop]
   [fintrack.calendar :as calendar]
   [fintrack.gateway.legacy :as legacy]
   [fintrack.service.json :as json]))

(set! *warn-on-reflection* true)

(def ^:private runs 300)
(def ^:private seed #uuid "00000000-0000-0001-0000-000000000002")
(def ^:private today (calendar/parse-date "2026-04-15"))
(def ^:private old-id "1b2c3d4e-0000-4000-8000-000000000001")

(defn- convert
  [content]
  (let [file (if (bytes? content) content (.getBytes (str content) "UTF-8"))]
    (legacy/convert seed today file)))

(defn- converted
  "Converts a file and returns it as the services receive it, or the failure."
  [content]
  (let [result (convert content)
        found  (railway/unwrap result)]
    (if (railway/left? result)
      found
      (json/parse (json/write found)))))

(defn- saved
  [file-name]
  (slurp (io/resource (str "fintrack/gateway/" file-name))))

(defn- file
  "Returns a file of the second application with some parts, and the others
   empty."
  [parts]
  (String. (json/write (merge {"schemaVersion"        1
                               "lancamentos"          []
                               "historicoArquivos"    []
                               "orcamentosPorMes"     {}
                               "recorrentesTemplates" []
                               "customCategorias"     []
                               "metas"                []}
                              parts))
           "UTF-8"))

(def ^:private entry
  {"descricao" "a" "valor" 1 "data" "2026-04-01" "tipo" "saida"})

(def ^:private draft {"valor" 0 "data" "" "tipo" "saida"})

(defn- closing
  [entries]
  {"nome" "2026-04" "origem" "fechamento-interno" "lancamentos" entries})

(defn- only-transaction
  [changes]
  (-> (converted (file {"lancamentos" [(merge entry changes)]}))
      (get-in [:ledger :transactions 0])))

;; Whole files

(deftest both-formats-give-the-same-backup
  (is (= (converted (saved "first.edn")) (converted (saved "second.json")))))

(deftest everything-in-the-ledger-is-kept
  (let [{:keys [ledger drafts]} (converted (saved "first.edn"))
        {:keys [categories archives transactions recurring]} ledger
        by-description (into {} (map (juxt :description identity)) transactions)
        in-entry       (fn [& path] (get-in by-description path))]
    (is (= 1 drafts))
    (is (= [["Pets" false] ["lazer (2)" false] ["Categoria removida" true]]
           (map (juxt :label :removed) categories)))
    (is (= [["fechamento" "2026-03"] ["importacao" nil]]
           (map (juxt :origin :month) archives)))
    (is (= 6 (count (set (map :id transactions)))))
    (is (= 3334 (in-entry "Curso (3/3)" :amount_cents)))
    (is (= 3 (in-entry "Curso (3/3)" :installment :number)))
    (is (= (str "custom-" old-id) (in-entry "Ração \"premium\"" :category)))
    (is (= [(:id (archives 0)) (:id (archives 0)) (:id (archives 1))]
           [(in-entry "Aluguel de março" :archive_id)
            (in-entry "Esquecido" :archive_id)
            (in-entry "Antigo" :archive_id)]))
    (is (= "entrada" (in-entry "Sem descrição" :direction)))
    (is (= [[5 "2026-04"]] (map (juxt :day :last_month) recurring)))))

(deftest everything-in-the-goals-is-kept
  (let [{:keys [goals]} (converted (saved "first.edn"))]
    (is (= [["divida" 100000 "2026-12" "2026-01-01"]]
           (map (juxt :kind :target_cents :deadline :created_on)
                (:goals goals))))
    (is (= [45050] (map :limit_cents (:budgets goals))))
    (is (= [] (:contributions goals)))))

(deftest other-files
  (are [content] (= (railway/failure :not-legacy) (convert content))
    ""
    "{"
    "[]"
    "{}"
    "{:schema-version 2}"
    "{\"schemaVersion\": 1}"
    "{:a"
    "{:a \"b"
    "#"
    (byte-array [0xFF])
    (str/join (repeat 9000 "("))))

;; Rows

(deftest a-draft-is-left-behind-whatever-else-it-misses
  (is (= 4
         (:drafts (converted
                   (file {"lancamentos"          [draft {}]
                          "recorrentesTemplates" [{"valor" 0
                                                   "tipo"  "saida"
                                                   "dia"   ""}]
                          "historicoArquivos"    [(closing [draft])]}))))))

(deftest a-row-that-makes-no-sense-refuses-the-file
  (testing "every one of them is named"
    (is (= {:error  :invalid-rows
            :places ["lancamentos[0]"
                     "recorrentes-templates[0]"
                     "metas[0]"
                     "orcamentos-por-mes.abril"]}
           (converted
            (file {"lancamentos"          [(assoc entry "data" "ontem")]
                   "recorrentesTemplates" [{"valor" "x"}]
                   "metas"                [{"valorAlvo" -1}]
                   "orcamentosPorMes"     {"abril" {}}})))))
  (testing "an entry of another month is not in a closing"
    (is (= ["historico-arquivos[0].lancamentos[0]"]
           (:places
            (converted
             (file {"historicoArquivos"
                    [(closing [(assoc entry "data" "2026-05-01")])]})))))))

(deftest categories-that-became-built-in-later
  (testing "a category keeps its name"
    (let [written (file {"customCategorias" [{"id" old-id "label" "Salário"}]})]
      (is (= ["Salário"]
             (map :label (get-in (converted written) [:ledger :categories]))))))
  (testing "a code is itself"
    (let [written (file {"lancamentos" [(assoc entry "categoria" "mercado")]})
          ledger  (:ledger (converted written))]
      (is (= ["mercado"] (map :category (:transactions ledger))))
      (is (= [] (:categories ledger))))))

(deftest a-category-has-one-budget-in-a-month
  (let [months {"2026-05" {"moradia" 10}
                "2026-04" {"viagens"     100
                           "brindes"     50.5
                           "outro"       1
                           "alimentacao" 7}}]
    (is (= [["2026-04" "alimentacao" 700]
            ["2026-04" "outro" 15150]
            ["2026-05" "moradia" 1000]]
           (map (juxt :month :category :limit_cents)
                (-> (converted (file {"orcamentosPorMes" months}))
                    (get-in [:goals :budgets])))))))

(defn- repeated
  [size letter]
  (str/join (repeat size letter)))

(deftest a-long-description-also-goes-to-the-note
  (are [expected description note]
       (= expected
          (:note (only-transaction {"descricao" description "nota" note})))
    (str (repeated 300 "d") "\nx") (repeated 300 "d") "x"
    (repeated 1000 "n")            (repeated 300 "d") (repeated 1000 "n")
    (repeated 1000 "ç")            "a"                (repeated 1001 "ç"))
  (testing "a letter that takes two places is never cut"
    (is (= (repeated 200 "🐶")
           (:description (only-transaction
                          {"descricao" (repeated 201 "🐶")}))))))

(deftest a-purchase-has-as-many-parts-as-the-ledger-keeps
  (are [expected parts]
       (= expected
          (get-in (only-transaction {"parcelamentoId" old-id
                                     "parcelaAtual"   1
                                     "parcelasTotais" parts})
                  [:installment :count]))
    2147483647 2147483647
    nil        2147483648))

(defn- whole-entry?
  [{:keys [amount_cents description date]}]
  (and (pos? amount_cents)
       (not (str/blank? description))
       (some? date)))

(check/defspec an-entry-refuses-the-file-or-becomes-complete
  runs
  (prop/for-all [amount      (gen/elements [1 33.335 1e9 -1 0 "x" nil])
                 day         (gen/fmap str/join
                                       (gen/vector
                                        (gen/elements "0123456789-T")
                                        0
                                        12))
                 description (gen/fmap str/join
                                       (gen/vector
                                        (gen/elements "ab \tç€\"\\")
                                        0
                                        210))]
    ;; Most random texts are no day at all.
    (let [row  {"valor"     amount
                "data"      (if (< 6 (count day)) "2026-04-01" day)
                "descricao" description}
          found (converted (file {"lancamentos" [(merge entry row)]}))]
      (or (= :invalid-rows (:error found))
          (every? whole-entry? (get-in found [:ledger :transactions]))))))
