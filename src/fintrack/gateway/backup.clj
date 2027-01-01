(ns fintrack.gateway.backup
  "Gathers what every service keeps about a person in one file, and puts it
   back. A backup is a map of :ledger and :goals, each one a content of
   fintrack.gateway.backup.content: the gateway does not look inside them.

   A keeper is a service that keeps part of the data of a person, as a map of
   functions that may fail:
   - :current, without arguments, returns everything that it keeps
   - :check, of a content, refuses what it would not accept, and changes nothing
   - :replace, of a content, puts it in the place of everything that it keeps"
  (:require
   [borba.railway :as railway]
   [fintrack.gateway.backup.content :as content]
   [fintrack.result :as result]
   [fintrack.service.json :as json])
  (:import
   (java.io ByteArrayOutputStream)))

(set! *warn-on-reflection* true)

;; The file

(def ^:private file-format
  "Tells a file of this platform from any other JSON."
  "fintrack-backup")

(def ^:private version
  "It changes when an older gateway could not read the file."
  2)

(defn parse
  "Reads a file of this platform, or returns nil. Every export has something in
   each part, even for a person without any data: a service would read an empty
   one as an order to erase everything.
   - file: its bytes"
  [file]
  (let [members (into {} (content/members file))
        {found-format "format" found-version "version"} members]
    (when (and found-format
               found-version
               (= file-format (json/parse found-format))
               (= version (json/parse found-version)))
      (let [ledger (some-> (get members "ledger") content/whole)
            goals  (some-> (get members "goals") content/whole)]
        (when (and ledger goals)
          {:ledger ledger :goals goals})))))

(defn render
  "Returns the bytes of the file that `parse` reads.
   - exported-on: the day of the export
   - backup: the backup"
  ^bytes [exported-on backup]
  (let [written (ByteArrayOutputStream.)
        add     (fn [^bytes piece] (.writeBytes written piece))]
    (doseq [[separator member-name value]
            [["{" "format" (json/write file-format)]
             ["," "version" (json/write version)]
             ["," "exported_on" (json/write exported-on)]
             ["," "ledger" (:ledger backup)]
             ["," "goals" (:goals backup)]]]
      (add (.getBytes (str separator "\"" member-name "\":") "UTF-8"))
      (add value))
    (add (.getBytes "}" "UTF-8"))
    (.toByteArray written)))

;; The services

(defn export
  "Gathers the data of a person in a backup, or returns the failure of a
   service.
   - ledger: the keeper of the ledger
   - goals: the keeper of the goals"
  [ledger goals]
  (result/attempt [[kept-ledger kept-goals]
                   (result/at-once (:current ledger) (:current goals))]
    (railway/right {:ledger kept-ledger :goals kept-goals})))

(defn- replace-both
  "Replaces the data in both services. When one fails, the ledger goes back to
   what it was: it may have changed even when it seems to have failed, if only
   its answer was lost."
  [{:keys [ledger goals]}
   backup
   previous]
  (let [done (result/attempt [_ ((:replace ledger) (:ledger backup))]
               ((:replace goals) (:goals backup)))]
    (when (railway/left? done)
      ((:replace ledger) previous))
    done))

(defn restore!
  "Replaces the data of a person in every service, or in none, and returns the
   failure of what did not work. Both check the file before either one changes.

   Once a change starts, it goes on even when nobody waits for the answer
   anymore: to stop halfway would mix two sets of data. The time limits of each
   request end it.
   - ledger: the keeper of the ledger
   - goals: the keeper of the goals
   - backup: the backup"
  [ledger
   goals
   backup]
  (result/attempt [_        (result/at-once #((:check ledger) (:ledger backup))
                                            #((:check goals) (:goals backup)))
                   previous ((:current ledger))]
    @(future (replace-both {:ledger ledger :goals goals} backup previous))))
