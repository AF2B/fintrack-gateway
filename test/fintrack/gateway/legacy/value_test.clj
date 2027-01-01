(ns fintrack.gateway.legacy.value-test
  (:require
   [clojure.string :as str]
   [clojure.test :refer [are deftest is testing]]
   [clojure.test.check.clojure-test :as check]
   [clojure.test.check.generators :as gen]
   [clojure.test.check.properties :as prop]
   [fintrack.gateway.legacy.value :as value]))

(set! *warn-on-reflection* true)

(def ^:private runs 300)
(def ^:private too-deep 9000)

(deftest what-the-first-application-wrote
  (is (= {"a.b-c" nil
          "d"     ["1" "2.5"]
          "e f"   ["g-h"]
          "a.b-i" "1b2c3d4e-0000-4000-8000-000000000010"}
         (value/parse-edn
          (str "#:a.b{:c nil, :_/d [1 2.5M], \"e f\" (:g/h),"
               " :i #uuid \"1b2c3d4e-0000-4000-8000-000000000010\"}"))))
  (testing "the space of an entry is dropped"
    (is (= {"valor" "1"} (value/parse-edn "#:fintrack.specs{:valor 1}")))))

(deftest a-text-that-is-not-edn
  (are [written] (nil? (value/parse-edn written))
    ""
    "{"
    "{:a"
    "{:a \"b"
    "{:a 1"
    "#"
    "[1"
    "1 2"
    "}"
    "\"\\x\""
    "\"a\\"
    "[\\a]"
    (str (str/join (repeat too-deep "[")) (str/join (repeat too-deep "]")))
    (str/join (repeat too-deep "("))))

(defn- parse
  [^String written]
  (value/parse (.getBytes written "UTF-8")))

(deftest what-the-second-application-wrote
  (is (= {"valor-alvo" "33.335" "itens" [nil "a" nil]}
         (parse "{\"valorAlvo\":33.335,\"itens\":[null,\"a\",true]}")))
  (testing "a file saved again by an editor"
    (is (= {"a" "1"} (parse "\uFEFF{\"a\":1}"))))
  (testing "a number keeps its value, whatever its form is"
    (is (= ["10000000000" "0.5" "0.00000015"]
           (parse "[1e10,0.50,1.5e-7]")))))

(check/defspec any-text-is-read-back
  runs
  (prop/for-all [written (gen/fmap str/join
                                   (gen/vector
                                    (gen/one-of
                                     [gen/char-ascii
                                      (gen/elements "\"\\\n\t\rçã€")])))]
    (= written (value/parse-edn (pr-str written)))))
