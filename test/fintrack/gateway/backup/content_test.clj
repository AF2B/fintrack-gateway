(ns fintrack.gateway.backup.content-test
  (:require
   [clojure.string :as str]
   [clojure.test :refer [are deftest is testing]]
   [clojure.test.check.clojure-test :as check]
   [clojure.test.check.generators :as gen]
   [clojure.test.check.properties :as prop]
   [fintrack.gateway.backup.content :as content]
   [fintrack.service.json :as json]))

(set! *warn-on-reflection* true)

(def ^:private runs 300)

(defn- utf-8
  ^bytes [^String written]
  (.getBytes written "UTF-8"))

(defn- written
  [^bytes content]
  (when content
    (String. content "UTF-8")))

(defn- members
  [object]
  (some->> (content/members (utf-8 object))
           (mapv (fn [[member-name value]] [member-name (written value)]))))

(deftest members-of-an-object
  (testing "spaces are allowed where JSON allows them"
    (is (= [["a" "[ 1 , 2 ]"] ["b" "null"]]
           (members " { \"a\" : [ 1 , 2 ] ,\n\t\"b\" : null } \r\n"))))
  (testing "a name may be written with escapes"
    (is (= [["a\"" "1"]] (members "{\"\\u0061\\\"\":1}"))))
  (testing "an object without members"
    (is (= [] (members " { } ")))))

(deftest anything-else-has-no-members
  (are [object] (nil? (members object))
    ""
    "{"
    "[]"
    "1"
    "\"a\""
    "{\"a\"}"
    "{\"a\":}"
    "{\"a\":1,}"
    "{a:1}"
    "{\"a\":1}x"
    "{\"a\":\"\\\"}"))

(deftest a-content-is-an-object-with-something-in-it
  (are [expected object] (= expected (written (content/whole (utf-8 object))))
    "{\"a\":1}" "{\"a\":1}"
    "{\"a\":1}" " {\"a\":1} "
    nil         "{}"
    nil         "{ }"
    nil         "[1]"
    nil         "{\"a\":1"
    nil         "{\"a\":1}}"))

;; Any object

(def ^:private gen-text
  "Texts with what could be taken for the end of something."
  (gen/fmap str/join
            (gen/vector (gen/one-of [(gen/elements (seq "\"\\{}[],: \n/ç€"))
                                     gen/char-ascii])
                        0
                        8)))

(def ^:private gen-value
  (gen/recursive-gen (fn [inside]
                       (gen/one-of [(gen/vector inside 0 4)
                                    (gen/map gen-text inside)]))
                     (gen/one-of [(gen/return nil)
                                  gen/boolean
                                  gen/small-integer
                                  gen-text])))

(def ^:private gen-members (gen/map gen-text gen-value {:max-elements 6}))

(check/defspec the-parts-are-what-a-reader-finds
  runs
  (prop/for-all [object gen-members]
    (= (update-vals object #(json/parse (json/write %)))
       (into {}
             (map (fn [[member-name value]] [member-name (json/parse value)]))
             (content/members (json/write object))))))

(check/defspec an-object-that-was-cut-is-refused
  runs
  (prop/for-all [object  gen-members
                 portion (gen/double* {:min 0 :max 1 :NaN? false})]
    (let [whole (json/write object)
          size  (long (* portion (dec (alength whole))))
          cut   (byte-array (take size whole))]
      (and (nil? (content/members cut))
           (nil? (content/whole cut))))))
