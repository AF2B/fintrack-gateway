(ns fintrack.gateway.own
  "What the gateway answers by itself: who is signed in, and the backup of
   everything."
  (:require
   [borba.handlers.registry :as registry]
   [borba.railway :as railway]
   [fintrack.gateway.backup :as backup]
   [fintrack.gateway.backup.content :as content]
   [fintrack.gateway.door :as door]
   [fintrack.gateway.forward :as forward]
   [fintrack.gateway.legacy :as legacy]
   [fintrack.identifier :as identifier]
   [fintrack.result :as result]
   [fintrack.service.client :as client]
   [fintrack.service.file :as file]
   [fintrack.service.http :as http]
   [fintrack.service.json :as json]
   [fintrack.service.log :as log]
   [fintrack.service.problem :as problem]
   [integrant.core :as ig])
  (:import
   (java.time Clock LocalDate)))

(set! *warn-on-reflection* true)

;; The services that keep something

(def ^:private backup-path "/backup")

(def ^:private time-limit-ms
  "The longest wait for each answer. A restore needs five of them, and the
   gateway waits for a little more than that."
  15000)

(def ^:private status-done 204)

(def ^:private refusals
  "The statuses of a service that reads a file and does not accept it."
  #{400 422})

(defn- unusable
  [{:keys [service request-id]}
   reason]
  (log/warning "a service did not help with a backup"
               {:service (name service) :request-id request-id :error reason})
  (problem/refuse forward/service-unavailable))

(defn- refused
  "Returns the failure that tells where a file is wrong. Without fields, the
   whole part is."
  [service answer]
  (let [told   (json/parse answer)
        fields (when (map? told) (:fields told))]
    (problem/invalid-fields
     (if (seq fields)
       (map #(str (name service) "." %) fields)
       [(name service)]))))

(defn- current
  [{:keys [client owner request-id] :as context}]
  (result/attempt [answer (client/send-request client
                                               {:owner      owner
                                                :request-id request-id
                                                :path       backup-path})]
    ;; An answer that was cut would become a backup that nobody can restore.
    (if-let [whole (content/whole answer)]
      (railway/right whole)
      (unusable context "the answer is not whole"))))

(defn- put
  [{:keys [client owner request-id service] :as context}
   dry-run
   content]
  (result/attempt [{:keys [status body]}
                   (client/exchange client
                                    {:owner      owner
                                     :request-id request-id
                                     :method     "PUT"
                                     :path       backup-path
                                     :query      {:dry_run dry-run}
                                     :headers    {"Content-Type"
                                                  json/media-type}
                                     :body       content})]
    (cond
      (= status-done status)      (railway/right nil)
      (contains? refusals status) (refused service body)
      :else                       (unusable context (str "status " status)))))

(defn- keeper
  "Returns the keeper of the data that a service has of who makes a request."
  [clients
   service
   request]
  (let [context {:client     (get clients service)
                 :service    service
                 :owner      (:owner request)
                 :request-id (:request-id request)}]
    {:current #(current context)
     :check   #(put context true %)
     :replace #(put context false %)}))

(defmethod ig/init-key :fintrack.gateway/keepers
  [_ addresses]
  (update-vals addresses
               #(client/create {:address       %
                                :time-limit-ms time-limit-ms
                                :on-failure    forward/service-unavailable})))

(defmethod ig/halt-key! :fintrack.gateway/keepers
  [_ clients]
  (run! client/close! (vals clients)))

;; The routes

(def ^:private max-backup-bytes
  "Whatever was exported must come back, and the receipts alone may take 27 MB."
  (* 64 1024 1024))

(def ^:private unreadable-backup
  (problem/problem 400
                   "unreadable_backup"
                   "The file is not a backup this version can read"))

(defn- today
  ^LocalDate [^Clock clock]
  (LocalDate/now clock))

(defmethod registry/handler :gateway.own/session
  [_ _components]
  (door/signed-in
   (fn [{:keys [person]}]
     (http/ok (select-keys person [:email :shared?])))))

(defmethod registry/handler :gateway.own/export
  [_ {:keys [keepers clock]}]
  (door/signed-in
   (fn [request]
     (result/attempt [gathered (backup/export (keeper keepers :ledger request)
                                              (keeper keepers :goals request))]
       (let [date (today clock)]
         (file/response {:file-name  (str "fintrack-backup-" date ".json")
                         :media-type json/media-type
                         :purpose    :download
                         :content    (backup/render date gathered)}))))))

(defn- read-backup
  "Reads a file of the platform, or of an application before it, and returns the
   :backup and how many :drafts stay behind, or the failure of any other one."
  [file date]
  (if-let [own (backup/parse file)]
    (railway/right {:backup own :drafts 0})
    (let [converted (legacy/convert (identifier/create) date file)
          found     (railway/unwrap converted)]
      (if (railway/left? converted)
        (case (:error found)
          :not-legacy   (problem/refuse unreadable-backup)
          :invalid-rows (problem/invalid-fields (:places found)))
        (railway/right {:backup {:ledger (json/write (:ledger found))
                                 :goals  (json/write (:goals found))}
                        :drafts (:drafts found)})))))

(defmethod registry/handler-body :gateway.own/restore
  [_]
  {:kind :bytes :max-body-bytes max-backup-bytes})

(defmethod registry/handler :gateway.own/restore
  [_ {:keys [keepers clock]}]
  (door/signed-in
   (fn [{:keys [body-bytes] :as request}]
     (result/attempt [{:keys [backup drafts]}
                      (read-backup body-bytes (today clock))

                      _ (backup/restore! (keeper keepers :ledger request)
                                         (keeper keepers :goals request)
                                         backup)]
       (http/ok {:skipped-drafts drafts})))))
