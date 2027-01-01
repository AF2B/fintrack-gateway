(ns fintrack.gateway.backup.content
  "Takes the parts of a JSON object apart without reading what is in them. A
   backup may have 64 MB, and as data in the memory it would take more than ten
   times that. A content is a JSON object with something in it, as bytes.

   It only finds where each value ends. Whether a value is valid is up to who
   reads it."
  (:require
   [fintrack.service.json :as json])
  (:import
   (java.util Arrays)))

(set! *warn-on-reflection* true)

(def ^:private cut
  "Where a value ends, when the text ends before it."
  -1)

(defn- letter-at
  "Returns the letter at a position, or nil after the end. Every letter that
   matters here has a single byte."
  [^bytes text ^long position]
  (when (< position (alength text))
    (char (bit-and 0xFF (aget text position)))))

(defn- space?
  "Tells whether a letter is one of the only spaces of JSON."
  [letter]
  (case letter
    (\space \newline \return \tab) true
    false))

(defn- skip-spaces
  ^long [text ^long start]
  (loop [position start]
    (if (space? (letter-at text position))
      (recur (inc position))
      position)))

(defn- end-of-string
  "Finds where a string ends, from its first letter."
  ^long [text ^long start]
  (loop [position start]
    (case (letter-at text position)
      nil (long cut)
      \"  (inc position)
      \\  (recur (+ position 2))
      (recur (inc position)))))

(defn- end-of-value
  "Finds where the value at a position ends. A number or a word ends where
   something else starts, so one at the very end of the text counts as cut."
  ^long [text ^long start]
  (loop [position start
         depth    0]
    (let [letter (letter-at text position)
          after  (inc position)]
      (case letter
        nil     (long cut)
        \"      (let [end (end-of-string text after)]
                  (if (or (zero? depth) (= end (long cut)))
                    end
                    (recur end depth)))
        (\{ \[) (recur after (inc depth))
        (\} \]) (case depth
                  0 position
                  1 after
                  (recur after (dec depth)))
        (if (and (zero? depth)
                 (or (= \, letter) (= \: letter) (space? letter)))
          position
          (recur after depth))))))

(defn- value-at
  "Returns where the value at a position starts and ends, or nil when there is
   none, or when it is cut."
  [text position]
  (let [start (skip-spaces text position)
        end   (end-of-value text start)]
    (when (< start end)
      [start end])))

(defn- piece
  ^bytes [^bytes text [start end]]
  (Arrays/copyOfRange text (int start) (int end)))

(defn- ends?
  "Tells whether there is nothing else from a position."
  [text position]
  (nil? (letter-at text (skip-spaces text position))))

(defn- member-at
  "Returns the name, the text and the end of the member at a position, or nil."
  [text position]
  (when-let [[_ name-end :as written] (value-at text position)]
    (let [member-name (json/parse (piece text written))
          colon       (skip-spaces text name-end)]
      (when (and (string? member-name) (= \: (letter-at text colon)))
        (when-let [[_ end :as value] (value-at text (inc colon))]
          [member-name (piece text value) end])))))

(defn members
  "Returns the members of an object, as pairs of a name and the bytes of its
   value, or nil when the text is not a whole object.
   - text: the bytes of a JSON text"
  [text]
  (let [start (skip-spaces text 0)
        inside (skip-spaces text (inc start))]
    (when (= \{ (letter-at text start))
      (if (= \} (letter-at text inside))
        (when (ends? text (inc inside)) [])
        (loop [position inside
               found    []]
          (when-let [[member-name value end] (member-at text position)]
            (let [after (skip-spaces text end)
                  all  (conj found [member-name value])]
              (case (letter-at text after)
                \, (recur (inc after) all)
                \} (when (ends? text (inc after)) all)
                nil))))))))

(defn whole
  "Returns an object that is whole and has something in it, without what is
   around it, or nil.
   - text: the bytes of a JSON text"
  ^bytes [text]
  (when-let [[start end :as value] (value-at text 0)]
    (when (and (= \{ (letter-at text start))
               (not= \} (letter-at text (skip-spaces text (inc start))))
               (ends? text end))
      (piece text value))))
