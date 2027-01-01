(ns fintrack.gateway.backup-test
  (:require
   [borba.railway :as railway]
   [clojure.test :refer [are deftest is testing]]
   [fintrack.calendar :as calendar]
   [fintrack.gateway.backup :as backup]
   [fintrack.service.json :as json]
   [fintrack.service.problem :as problem]))

(set! *warn-on-reflection* true)

(def ^:private before (json/write {:content "old"}))
(def ^:private after (json/write {:content "new"}))
(def ^:private patience-ms 5000)

(def ^:private refusal (problem/invalid-fields ["goals.budgets[0]"]))
(def ^:private failure (problem/refuse problem/unavailable))

(defn- part
  "Returns a service that keeps a single value, and behaves in one way:
   - :works
   - :refuses, when it checks a file
   - :breaks, when it changes
   - :loses-answer, when it changes and then tells that it failed, only once"
  [behavior]
  {:content (atom before) :behavior (atom behavior)})

(defn- keeper
  [{:keys [content behavior]}]
  {:current #(railway/right @content)
   :check   (fn [_]
              (if (= :refuses @behavior) refusal (railway/right nil)))
   :replace (fn [value]
              (if (= :breaks @behavior)
                failure
                (do (reset! content value)
                    (if (= :loses-answer (first (reset-vals! behavior :works)))
                      failure
                      (railway/right nil)))))})

;; The file

(defn- written
  [^bytes content]
  (String. content "UTF-8"))

(defn- utf-8
  ^bytes [^String content]
  (.getBytes content "UTF-8"))

(defn- file-with
  ^bytes [ledger goals]
  (utf-8 (str "{\"format\":\"fintrack-backup\",\"version\":2,"
              "\"exported_on\":\"2026-04-15\",\"ledger\":"
              ledger
              ",\"goals\":"
              goals
              "}")))

(def ^:private full "{\"a\":[]}")

(deftest what-was-exported-comes-back
  (let [exported (railway/unwrap (backup/export (keeper (part :works))
                                                (keeper (part :works))))
        file     (backup/render (calendar/parse-date "2026-04-15")
                                (assoc exported :goals after))]
    (is (= "{\"content\":\"old\"}" (written (:ledger exported))))
    (is (= {:format      "fintrack-backup"
            :version     2
            :exported_on "2026-04-15"
            :ledger      {:content "old"}
            :goals       {:content "new"}}
           (json/parse file)))
    (is (= {:ledger "{\"content\":\"old\"}" :goals "{\"content\":\"new\"}"}
           (update-vals (backup/parse file) written)))))

(deftest other-files
  (are [file] (nil? (backup/parse (utf-8 file)))
    ""
    "[]"
    (str "{\"format\":\"other\",\"version\":2,"
         "\"ledger\":{\"a\":1},\"goals\":{\"a\":1}}")
    (str "{\"format\":\"fintrack-backup\",\"version\":3,"
         "\"ledger\":{\"a\":1},\"goals\":{\"a\":1}}")
    "{\"format\":\"fintrack-backup\",\"version\":2,\"ledger\":{\"a\":1}}"))

(deftest an-empty-part-would-erase-everything
  (is (some? (backup/parse (file-with full full))))
  (doseq [empty-part ["null" "{}" " { } " "[]" "\"\"" "0"]]
    (is (nil? (backup/parse (file-with empty-part full))))
    (is (nil? (backup/parse (file-with full empty-part))))))

;; Restoring

(defn- restored
  "Restores a backup in two services, and returns the result and whether each
   one has the new data."
  [ledger-behavior goals-behavior]
  (let [ledger (part ledger-behavior)
        goals  (part goals-behavior)
        result (backup/restore! (keeper ledger)
                                (keeper goals)
                                {:ledger after :goals after})]
    [result (= after @(:content ledger)) (= after @(:content goals))]))

(deftest a-restore-changes-everything-or-nothing
  (testing "both work"
    (is (= [(railway/right nil) true true] (restored :works :works))))
  (testing "goals that refuse the file change nothing"
    (is (= [refusal false false] (restored :works :refuses))))
  (testing "goals that fail bring the ledger back"
    (is (= [failure false false] (restored :works :breaks))))
  (testing "a ledger that fails changes nothing"
    (is (= [failure false false] (restored :breaks :works))))
  (testing "a ledger whose answer is lost goes back"
    (is (= [failure false false] (restored :loses-answer :works)))))

(deftest a-restore-ends-even-when-nobody-waits-for-it
  (let [changing (promise)
        left     (promise)
        finished (promise)
        ledger   (assoc (keeper (part :works))
                        :replace
                        (fn [_]
                          (deliver changing true)
                          (deref left)
                          (railway/right nil)))
        goals    (assoc (keeper (part :works))
                        :replace
                        (fn [_]
                          (deliver finished true)
                          (railway/right nil)))
        waiting  (future (backup/restore! ledger
                                          goals
                                          {:ledger after :goals after}))]
    (is (deref changing patience-ms false))
    (future-cancel waiting)
    (deliver left true)
    (is (deref finished patience-ms false))))
