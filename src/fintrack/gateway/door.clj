(ns fintrack.gateway.door
  "The way in: decides whether a request may pass, and who makes it."
  (:require
   [borba.railway :as railway]
   [clojure.string :as str]
   [fintrack.gateway.person :as person]
   [fintrack.service.http :as http]
   [fintrack.service.problem :as problem]
   [fintrack.text :as text]
   [integrant.core :as ig]))

(def ^:private forbidden 403)

(def ^:private cross-origin
  (problem/problem forbidden
                   "cross_origin"
                   "The request comes from another site"))

(def ^:private unknown-host
  (problem/problem forbidden
                   "unknown_host"
                   "The site only answers to localhost"))

;; Other sites

(def ^:private reading-methods #{:get :head :options})

(defn- without-scheme
  [origin]
  (second (str/split origin #"://" 2)))

(defn- same-site?
  "Tells whether a request comes from this site. An old browser only sends the
   origin, and a program sends nothing."
  [headers]
  (let [{fetched "sec-fetch-site" origin "origin" host "host"} headers]
    (cond
      fetched (contains? #{"same-origin" "none"} fetched)
      origin  (and (some? host)
                   (= (text/lower host)
                      (some-> (without-scheme origin) text/lower)))
      :else   true)))

(defn- may-pass?
  "Stops another site from acting with the session of a person that visits it.
   Reading is safe: no other site sees the answer."
  [{:keys [request header-params]}]
  (or (contains? reading-methods (:request-method request))
      (same-site? header-params)))

;; Who is signed in

(defn- without-store
  "Tells everybody on the way to keep nothing."
  [response]
  (if (railway/left? response)
    response
    (update response :headers #(merge {"Cache-Control" "no-store"} %))))

(defn signed-in
  "Returns a handler that refuses a request from nobody, or from another site,
   and gives the others to an action, with the :person and with their :owner.
   - action: a function of the request that returns a response or a failure"
  [action]
  (http/open
   (fn [{:keys [components header-params] :as request}]
     (if (may-pass? request)
       (let [found  (person/who (:people components) header-params)
             person (railway/unwrap found)]
         (if (railway/left? found)
           (problem/refuse (case (:error person)
                             :not-signed-in problem/unauthenticated
                             :another-host  unknown-host))
           (without-store (action (assoc request
                                         :person person
                                         :owner  (:owner person))))))
       (problem/refuse cross-origin)))))

(defn- mode-of
  [written]
  (or (get person/modes written)
      (throw (ex-info "IDENTITY_MODE must be proxy or single" {}))))

(defn- families-of
  [written]
  (let [families (person/parse-families written)]
    (if (railway/left? families)
      (throw (ex-info (str "FAMILIES must be one family in each line, with two"
                           " or more addresses that are in no other: see line "
                           (:line (railway/unwrap families)))
                      {}))
      families)))

(defmethod ig/init-key :fintrack.gateway/people
  [_ {:keys [mode families]}]
  {:mode (mode-of mode) :families (families-of families)})
