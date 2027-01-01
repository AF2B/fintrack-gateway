(ns fintrack.gateway.person
  "Finds out who makes a request, and whose data they use. A person is a map:
   - :owner, a UUID that is always the same and tells nothing about the person
   - :email, which is empty when nobody signs in, and never goes to the log
   - :shared?, which tells whether other people use the same data"
  (:require
   [borba.railway :as railway]
   [clojure.string :as str]
   [fintrack.result :as result]
   [fintrack.text :as text])
  (:import
   (java.net InetAddress)
   (java.nio ByteBuffer)
   (java.security MessageDigest)
   (java.util UUID)))

(set! *warn-on-reflection* true)

(def email-header
  "Carries the address that the login proxy verified. Only that proxy may reach
   the gateway: the header is trusted as it comes."
  "x-forwarded-email")

(def modes
  "How to know who is asking, by the name of each way:
   - :proxy, when the login proxy in front of the gateway tells it
   - :single, when there is only one person, who never signs in. It is only for
     a gateway that no other machine reaches"
  {"proxy" :proxy "single" :single})

(def ^:private only-person
  "The name of who never signs in. It is never equal to an address, which always
   has an @."
  "local")

;; Owners

(def ^:private platform
  "The namespace of the owners. Changing it would separate every person from
   their data."
  #uuid "5d0c1b1e-6c0f-5f0a-9f53-6a0f4c1de7a2")

(def ^:private version-mask (bit-not 0xF000))
(def ^:private version-5 0x5000)
(def ^:private variant-mask 0x3FFFFFFFFFFFFFFF)
(def ^:private variant Long/MIN_VALUE)

(defn- owner-of
  "Returns the identifier of a name, as RFC 9562 defines in version 5."
  [^String person-name]
  (let [^UUID space platform
        digest      (doto (MessageDigest/getInstance "SHA-1")
                      (.update (-> (ByteBuffer/allocate (* 2 Long/BYTES))
                                   (.putLong (.getMostSignificantBits space))
                                   (.putLong (.getLeastSignificantBits space))
                                   (.array)))
                      (.update (.getBytes person-name "UTF-8")))
        written     (ByteBuffer/wrap (.digest digest))
        high        (.getLong written)
        low         (.getLong written)]
    (UUID. (bit-or (bit-and high version-mask) version-5)
           (bit-or (bit-and low variant-mask) variant))))

(defn- person-of
  [person-name email]
  {:owner (owner-of person-name) :email email :shared? false})

;; Who is asking

(defn- parse-email
  "Returns an address in the only form that this namespace compares, or nil."
  [written]
  (let [email (text/lower (text/strip (or written "")))]
    (when (re-matches #"[^, ]*@[^, ]*" email)
      email)))

(defn- without-port
  [host]
  (str/replace host #"(?<=.):[0-9]*$" ""))

(defn- address?
  [host]
  (try
    (some? (InetAddress/ofLiteral (str/replace host #"^\[+|\]+$" "")))
    (catch IllegalArgumentException _
      false)))

(defn- this-machine?
  "Refuses names that anyone can register. A site may point its own name at this
   machine, and the browser of the person would then let that site read every
   answer. Nobody can do the same with an address or with localhost."
  [host]
  (let [written (text/lower (or host ""))
        local?  (fn [candidate]
                  (or (address? candidate)
                      (re-matches #"(?:.*\.)?localhost\.*" candidate)))]
    (boolean (some local? [written (without-port written)]))))

(defn identify
  "Returns who makes a request, or the failure: :not-signed-in when the login
   proxy did not tell it, and :another-host when the request came by a name that
   is not of this machine.
   - mode: a value of `modes`
   - headers: the headers, with lower-case names"
  [mode headers]
  (case mode
    :single
    (if (this-machine? (get headers "host"))
      (railway/right (person-of only-person ""))
      (railway/failure :another-host))

    :proxy
    ;; A repeated header comes with a comma, which no address has: it means that
    ;; someone else wrote it too.
    (if-let [email (parse-email (get headers email-header))]
      (railway/right (person-of email email))
      (railway/failure :not-signed-in))))

;; Families

(defn- family
  "Returns the addresses of a line, or nil when they are not two or more good
   ones, each of them only once."
  [line]
  (let [members (map parse-email (remove str/blank?
                                         (str/split line #"[, \t\r]+")))]
    (when (and (<= 2 (count members))
               (every? some? members)
               (apply distinct? members))
      members)))

(defn- add-family
  [holders [number line]]
  (if (str/blank? (str/replace line "," " "))
    holders
    (let [members (family line)]
      (if (and members (not-any? holders members))
        (into holders (map (fn [member] [member (first members)])) members)
        (railway/failure :invalid-family {:line number})))))

(defn parse-families
  "Reads who uses the data of someone else: one family in each line, with the
   addresses separated by commas or spaces, the holder first. Returns a map from
   each address to the one of its holder, or the failure :invalid-family with
   the :line. Only who runs the platform decides it, so no request can enter a
   family.

   What is wrong never repeats an address: settings that fail end up in the log.
   - written: the setting"
  [written]
  (let [lines (map-indexed (fn [index line] [(inc index) line])
                           (str/split-lines written))]
    (reduce (fn [holders line]
              (let [more (add-family holders line)]
                (if (railway/left? more) (reduced more) more)))
            {}
            lines)))

(defn join
  "Returns a person with the data of their family, when they have one.
   - families: what `parse-families` returned
   - person: the person"
  [families person]
  (if-let [holder (get families (:email person))]
    (assoc person :owner (owner-of holder) :shared? true)
    person))

(defn who
  "Returns who makes a request, with the data of their family, or the failure,
   as `identify` tells it.
   - people: a map of :mode and :families
   - headers: the headers, with lower-case names"
  [people headers]
  (let [{:keys [mode families]} people]
    (result/attempt [person (identify mode headers)]
      (railway/right (join families person)))))
