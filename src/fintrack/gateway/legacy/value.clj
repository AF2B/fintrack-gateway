(ns fintrack.gateway.legacy.value
  "Reads the files that the two applications before the platform wrote. The
   first one wrote EDN and the second one JSON, with the same content, and here
   both become the same data: maps whose keys are texts such as \"valor-alvo\",
   vectors, texts and nil. A number, a keyword and an identifier are the text
   that the file has."
  (:require
   [clojure.edn :as edn]
   [clojure.string :as str]
   [fintrack.decimal :as decimal]
   [fintrack.service.json :as json]
   [fintrack.text :as text])
  (:import
   (java.io PushbackReader StringReader)
   (java.nio ByteBuffer)
   (java.nio.charset CharacterCodingException StandardCharsets)))

(set! *warn-on-reflection* true)

(def ^:private max-bytes
  "Above what a browser lets an application keep. A larger file is something
   else, and as data it would take too much memory."
  (* 16 1024 1024))

(def ^:private max-depth
  "Far above what the applications wrote."
  32)

;; Names

(def ^:private entry-space
  "What qualifies the keywords of an entry in the first application."
  "fintrack.specs/")

(defn- keyword-text
  "Returns a keyword of the first application as the second one spells it:
   :orcamentos/por-mes is orcamentos-por-mes."
  [word]
  (let [qualified (subs (str word) 1)]
    (-> (or (text/without-prefix qualified entry-space) qualified)
        (str/replace "/" "-"))))

(defn- from-camel-case
  "Turns valorAlvo into valor-alvo, as the first application spelled it."
  [word]
  (str/replace word #"\p{Lu}" #(str "-" (text/lower %))))

;; Values

(defn- scalar-text
  [value]
  (cond
    (nil? value)                                 nil
    ;; No field of the old files uses true or false.
    (boolean? value)                             nil
    (keyword? value)                             (keyword-text value)
    (or (decimal? value) (instance? Double value)) (some-> (str value)
                                                           decimal/parse
                                                           decimal/render)
    :else                                        (str value)))

(defn- normal
  "Returns a value in the form that both formats share.
   - key-text: a function that returns the name of a key"
  [key-text value]
  (cond
    (map? value)        (into {}
                              (map (fn [[field inside]]
                                     [(key-text field)
                                      (normal key-text inside)]))
                              value)
    (sequential? value) (mapv #(normal key-text %) value)
    :else               (scalar-text value)))

(defn- json-key
  [field]
  (from-camel-case (subs (str field) 1)))

(defn- edn-key
  [field]
  (or (scalar-text field) ""))

;; EDN

(defn- plain-edn?
  "Tells whether a text is no deeper than the limit, which the reader does not
   check, and has no letter written alone, such as \\a, which no application
   wrote: a quote among them would hide what is deep."
  [^String written]
  (let [size (.length written)]
    (loop [position 0
           depth    0
           quoted?  false]
      (if (>= position size)
        true
        (let [letter (.charAt written position)
              after  (inc position)]
          (if quoted?
            (case letter
              \\ (recur (inc after) depth true)
              \" (recur after depth false)
              (recur after depth true))
            (case letter
              \\         false
              \"         (recur after depth true)
              (\{ \[ \() (if (< depth (long max-depth))
                           (recur after (inc depth) false)
                           false)
              (\} \] \)) (recur after (dec depth) false)
              (recur after depth false))))))))

(defn- read-form
  [reader]
  (edn/read {:eof ::end :default (fn [_tag value] value)} reader))

(defn- read-edn
  "Reads a text that has a single value, or returns ::end."
  [written]
  (if (plain-edn? written)
    (try
      (let [reader (PushbackReader. (StringReader. written))
            value  (read-form reader)]
        (if (= ::end (read-form reader)) value ::end))
      ;; The reader throws one of many kinds for a text that it does not accept.
      (catch RuntimeException _
        ::end))
    ::end))

;; Files

(defn- decoded
  "Returns the text of a file without the mark that some editors put at its
   start, or nil when it is not UTF-8."
  [^bytes file]
  (try
    (let [written (str (.decode (.newDecoder StandardCharsets/UTF_8)
                                (ByteBuffer/wrap file)))]
      (or (text/without-prefix written "\uFEFF") written))
    (catch CharacterCodingException _
      nil)))

(defn parse-edn
  "Reads what the first application wrote, or returns nil.
   - written: a text"
  [written]
  (let [value (read-edn written)]
    (when (not= ::end value)
      (normal edn-key value))))

(defn parse
  "Reads a file of either application, or returns nil.
   - file: its bytes"
  [^bytes file]
  (when (<= (alength file) (long max-bytes))
    (when-let [written (decoded file)]
      (let [value (json/parse written)]
        (if (= :invalid value)
          (parse-edn written)
          (normal json-key value))))))
