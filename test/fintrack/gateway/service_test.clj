(ns fintrack.gateway.service-test
  "The whole gateway, in front of services that this namespace starts."
  (:require
   [clojure.string :as str]
   [clojure.test :refer [are deftest is testing]]
   [fintrack.gateway.person :as person]
   [fintrack.service.http :as http]
   [fintrack.service.testing :as testing])
  (:import
   (com.sun.net.httpserver HttpExchange HttpHandler HttpServer)
   (java.io ByteArrayInputStream)
   (java.net InetSocketAddress Socket URI)
   (java.net.http HttpClient HttpRequest HttpRequest$BodyPublishers
                  HttpResponse HttpResponse$BodyHandlers)
   (java.time Clock Instant ZoneOffset)
   (java.util.concurrent Executors)
   (java.util.function Supplier)))

(set! *warn-on-reflection* true)

(def ^:private fixed-clock
  (Clock/fixed (Instant/parse "2026-04-15T12:00:00Z") ZoneOffset/UTC))

(def ^:private megabyte (* 1024 1024))
(def ^:private ana {person/email-header "ana@example.com"})

;; The services

(defn- received
  "Returns a request as data, with lower-case names of headers."
  [^HttpExchange exchange]
  {:method  (.getRequestMethod exchange)
   :address (str (.getRequestURI exchange))
   :headers (into {}
                  (map (fn [[header values]]
                         [(str/lower-case header) (vec values)]))
                  (.getRequestHeaders exchange))
   :body    (slurp (.getRequestBody exchange))})

(defn- start-service
  "Starts a service and returns it.
   - answer: a function of the request that returns the :status, the :headers
     and the :body"
  ^HttpServer [answer]
  (doto (HttpServer/create (InetSocketAddress. "127.0.0.1" 0) 0)
    (.setExecutor (Executors/newVirtualThreadPerTaskExecutor))
    (.createContext
     "/"
     (reify HttpHandler
       (handle [_ exchange]
         (let [{:keys [status headers body]
                :or   {status 200 body ""}} (answer (received exchange))
               content (.getBytes ^String body "UTF-8")]
           (doseq [[header value] headers]
             (.add (.getResponseHeaders exchange) header value))
           (if (pos? (alength content))
             (do (.sendResponseHeaders exchange status (alength content))
                 (.write (.getResponseBody exchange) content))
             (.sendResponseHeaders exchange status -1))
           (.close exchange)))))
    (.start)))

(defn- address-of
  [^HttpServer service]
  (str "http://127.0.0.1:" (.getPort (.getAddress service))))

(defn- with-gateway
  "Runs a scenario with a gateway in front of four services.
   - answers: a function that answers for all of them, or a map of one for each
     variable
   - environment: more settings
   - scenario: a function of who asks, without anybody signed in"
  ([answers scenario]
   (with-gateway answers {} scenario))
  ([answers
    environment
    scenario]
   (let [variables ["LEDGER_URL" "GOALS_URL" "REPORTING_URL" "COUPONS_URL"]
         started   (into {}
                         (map (fn [variable]
                                [variable
                                 (start-service (if (map? answers)
                                                  (get answers variable)
                                                  answers))]))
                         variables)]
     (try
       (testing/serving {:source      "fintrack/gateway/config.edn"
                         :environment (merge (update-vals started address-of)
                                             environment)
                         :change      #(assoc-in %
                                                 [:ig/system
                                                  :service/components
                                                  :clock]
                                                 fixed-clock)}
                        (fn [running]
                          (scenario (select-keys running [:address]))))
       (finally
         (doseq [^HttpServer service (vals started)]
           (.stop service 0)))))))

(defn- echo
  "Answers with what it received."
  [{:keys [method address body]}]
  {:body (str method " " address " " body)})

(defn- asked
  "Asks as Ana, who is signed in."
  ([gateway
    method
    path]
   (asked gateway method path nil {}))
  ([gateway
    method
    path
    body
    headers]
   (testing/ask gateway method path body (merge ana headers))))

(defn- by-name
  "Sends a request whose Host is any name, which the client of Java does not
   let, and returns the answer as a text."
  [gateway
   method
   path
   headers]
  (let [target (URI/create (:address gateway))]
    (with-open [socket (Socket. (.getHost target) (.getPort target))]
      (let [lines (concat [(str method " " path " HTTP/1.1")
                           "Connection: close"
                           "Content-Length: 0"]
                          (map (fn [[header value]] (str header ": " value))
                               headers)
                          ["" ""])]
        (doto (.getOutputStream socket)
          (.write (.getBytes (str/join "\r\n" lines) "UTF-8"))
          (.flush))
        (slurp (.getInputStream socket))))))

(defn- status-of
  [answer]
  (parse-long (second (str/split answer #" " 3))))

(defn- without-size
  "Sends a body without telling its size, and returns its status and its body."
  [gateway
   path
   ^bytes content]
  (with-open [client (HttpClient/newHttpClient)]
    (let [body     (HttpRequest$BodyPublishers/ofInputStream
                    (reify Supplier
                      (get [_] (ByteArrayInputStream. content))))
          request  (-> (HttpRequest/newBuilder
                        (URI/create (str (:address gateway) path)))
                       (.header person/email-header "ana@example.com")
                       (.POST body)
                       (.build))
          ^HttpResponse response (.send client
                                        request
                                        (HttpResponse$BodyHandlers/ofString))]
      [(.statusCode response) (.body response)])))

;; Where each request goes

(defn- named
  "Returns a service that only tells its name."
  [service-name]
  (constantly {:status  418
               :headers {"X-Request-ID" "from-the-service"}
               :body    service-name}))

(deftest each-path-reaches-its-service
  (with-gateway {"LEDGER_URL"    (named "ledger")
                 "GOALS_URL"     (named "goals")
                 "REPORTING_URL" (named "reporting")
                 "COUPONS_URL"   (named "coupons")}
    (fn [gateway]
      (are [service path]
           (let [reply   (asked gateway :get path)
                 request (get-in reply [:headers "x-request-id"])]
             (and (= [418 service] [(:status reply) (testing/text reply)])
                  (= "no-store" (get-in reply [:headers "cache-control"]))
                  (some? request)
                  (not= "from-the-service" request)))
        "ledger"    "/transactions?month=2026-04"
        "ledger"    "/months/2026-04/close"
        "ledger"    "/archives"
        "ledger"    "/accounts/1"
        "ledger"    "/transfers"
        "goals"     "/goals"
        "goals"     "/budgets/2026-04/outro"
        "reporting" "/reports/2026-04"
        "coupons"   "/coupons/link"))))

(deftest a-service-learns-the-owner-and-nothing-else
  (let [seen (atom nil)]
    (with-gateway (fn [request]
                    (reset! seen (:headers request))
                    {})
      (fn [gateway]
        (let [forged {http/owner-header "0199a1b2-0000-7000-8000-000000000001"
                      "Cookie"          "session=x"
                      "Authorization"   "Bearer x"
                      "X-Forwarded-For" "10.0.0.1"
                      "Idempotency-Key" "k"}
              reply  (asked gateway :get "/transactions" nil forged)]
          (is (= ["3de17e8e-dd97-5d2d-aa21-59772e9ca819"]
                 (get @seen http/owner-header)))
          (is (= ["k"] (get @seen "idempotency-key")))
          (is (not-any? @seen
                        ["cookie"
                         "authorization"
                         "x-forwarded-for"
                         person/email-header]))
          (is (= [(get-in reply [:headers "x-request-id"])]
                 (get @seen "x-request-id"))))))))

(deftest a-service-receives-the-same-address-and-body
  (with-gateway echo
    (fn [gateway]
      (is (= "PUT /accounts/a%20b?x=%7C&y the body"
             (testing/text (asked gateway
                                  :put
                                  "/accounts/a%20b?x=%7C&y"
                                  "the body"
                                  {}))))
      (is (= [200 "POST /archives the body"]
             (without-size gateway
                           "/archives"
                           (.getBytes "the body" "UTF-8")))))))

(deftest an-answer-keeps-its-media-type
  (doseq [media-type ["application/json"
                      "application/problem+json"
                      "application/pdf"
                      "text/html; charset=utf-8"]]
    (with-gateway (constantly {:headers {"Content-Type" media-type}
                               :body    "the body"})
      (fn [gateway]
        (is (= (str/replace media-type " " "")
               (-> (asked gateway :get "/transactions")
                   (get-in [:headers "content-type"])
                   (str/replace " " ""))))))))

(deftest a-file-has-a-limit
  (with-gateway echo
    (fn [gateway]
      (let [large (byte-array (inc (* 32 megabyte)) (byte \space))]
        (testing "told before"
          (is (= [413 "too_large"]
                 (testing/refusal
                  (asked gateway :post "/archives" large {})))))
        (testing "found on the way"
          (let [[status body] (without-size gateway "/archives" large)]
            (is (= 413 status))
            (is (str/includes? body "too_large"))))))))

(deftest a-service-that-does-not-answer
  (with-gateway echo {"GOALS_URL" "http://127.0.0.1:1"}
    (fn [gateway]
      (let [reply (asked gateway :get "/goals")]
        (is (= [502 "service_unavailable"] (testing/refusal reply)))
        (is (not (str/includes? (testing/text reply) "127.0.0.1")))))))

;; Who may pass

(deftest nobody-is-signed-in
  (with-gateway echo
    (fn [gateway]
      (doseq [path ["/session" "/backup" "/transactions" "/goals"]]
        (is (= [401 "unauthenticated"]
               (testing/refusal (testing/ask gateway :get path)))))
      (testing "the health is for anyone, and other paths name nothing"
        (is (= 204 (:status (testing/ask gateway :get "/healthz"))))
        (is (= 204 (:status (testing/ask gateway :get "/readyz"))))
        (is (= [404 "not_found"]
               (testing/refusal (testing/ask gateway :get "/nope"))))))))

(deftest a-family-shares-the-owner
  (with-gateway (fn [{:keys [headers]}]
                  {:body (first (get headers http/owner-header))})
    {"FAMILIES" "holder@example.com,ana@example.com"}
    (fn [gateway]
      (is (= (testing/text (asked gateway :get "/transactions"))
             (testing/text (testing/ask gateway
                                        :get
                                        "/transactions"
                                        nil
                                        {person/email-header
                                         "holder@example.com"}))))
      (is (= {:email "ana@example.com" :shared true}
             (testing/data (asked gateway :get "/session")))))))

(deftest who-is-signed-in
  (with-gateway echo
    (fn [gateway]
      (is (= {:email "ana@example.com" :shared false}
             (testing/data (asked gateway :get "/session")))))))

(deftest another-site-cannot-act
  (with-gateway echo
    (fn [gateway]
      (are [status method headers]
           (= status
              (status-of (by-name gateway
                                  method
                                  "/transactions"
                                  (merge {"Host" "money.example"}
                                         ana
                                         headers))))
        403 "POST"   {"Sec-Fetch-Site" "cross-site"}
        403 "DELETE" {"Sec-Fetch-Site" "same-site"}
        200 "POST"   {"Sec-Fetch-Site" "same-origin"}
        200 "POST"   {"Sec-Fetch-Site" "none"}
        200 "GET"    {"Sec-Fetch-Site" "cross-site"}
        403 "POST"   {"Origin" "https://evil.example"}
        200 "POST"   {"Origin" "https://Money.example"}
        403 "POST"   {"Origin" "null"}
        200 "POST"   {}))))

(deftest without-a-login-another-name-of-this-machine-cannot-read
  (with-gateway echo {"IDENTITY_MODE" "single"}
    (fn [gateway]
      (let [session #(by-name gateway "GET" "/session" {"Host" %})
            other   (session "evil.example:8000")]
        (is (= 200 (status-of (session "localhost:8000"))))
        (is (= 403 (status-of other)))
        (is (str/includes? other "unknown_host"))))))

(deftest settings-that-make-no-sense
  (are [message variable written]
       (= message
          (try
            (with-gateway echo {variable written} (constantly nil))
            (catch Exception failure
              (ex-message (last (take-while some?
                                            (iterate ex-cause failure)))))))
    "IDENTITY_MODE must be proxy or single"
    "IDENTITY_MODE"
    "none"

    (str "FAMILIES must be one family in each line, with two or more addresses"
         " that are in no other: see line 1")
    "FAMILIES"
    "ana@example.com"))

;; The backup

(defn- keeping
  [{:keys [method]}]
  (if (= "GET" method) {:body "{\"a\":1}"} {:status 204}))

(def ^:private platform-file
  (str "{\"format\":\"fintrack-backup\",\"version\":2,"
       "\"exported_on\":\"2026-04-15\","
       "\"ledger\":{\"a\":1},\"goals\":{\"b\":2}}"))

(def ^:private old-file
  (str "{\"schemaVersion\":1,"
       "\"lancamentos\":[{\"valor\":0,\"data\":\"2026-04-01\","
       "\"tipo\":\"saida\"}],"
       "\"historicoArquivos\":[],\"orcamentosPorMes\":{},"
       "\"recorrentesTemplates\":[],\"customCategorias\":[],\"metas\":[]}"))

(deftest the-export-is-a-file
  (with-gateway keeping
    (fn [gateway]
      (let [reply (asked gateway :get "/backup")]
        (is (= "attachment; filename=\"fintrack-backup-2026-04-15.json\""
               (get-in reply [:headers "content-disposition"])))
        (is (= {:format      "fintrack-backup"
                :version     2
                :exported_on "2026-04-15"
                :ledger      {:a 1}
                :goals       {:a 1}}
               (testing/data reply)))))))

(deftest a-part-that-is-cut-never-becomes-a-file
  (with-gateway (constantly {:body "{\"a\":[1,2"})
    (fn [gateway]
      (is (= [502 "service_unavailable"]
             (testing/refusal (asked gateway :get "/backup")))))))

(defn- restoring
  "Returns the status and the JSON of the answer to a restore."
  [service file]
  (let [answer (atom nil)]
    (with-gateway service
      (fn [gateway]
        (let [reply (asked gateway :put "/backup" file {})]
          (reset! answer [(:status reply)
                          (select-keys (testing/data reply)
                                       [:code :fields :skipped_drafts])]))))
    @answer))

(deftest a-restore
  (testing "a file of the platform"
    (is (= [200 {:skipped_drafts 0}] (restoring keeping platform-file))))
  (testing "a file of an old application"
    (is (= [200 {:skipped_drafts 1}] (restoring keeping old-file))))
  (testing "any other file"
    (is (= [400 {:code "unreadable_backup"}] (restoring keeping "{}"))))
  (testing "a service that refuses it names what is wrong"
    (is (= [422 {:code "invalid_value" :fields ["ledger.archives[0]"]}]
           (restoring (constantly {:status 422
                                   :body   "{\"fields\":[\"archives[0]\"]}"})
                      platform-file))))
  (testing "a service that refuses it without a reason"
    (is (= [422 {:code "invalid_value" :fields ["ledger"]}]
           (restoring (constantly {:status 422}) platform-file))))
  (testing "a service that breaks"
    (is (= [502 {:code "service_unavailable"}]
           (restoring (constantly {:status 418}) platform-file)))))

(deftest what-a-service-receives-in-a-restore
  (let [seen (atom [])]
    (restoring (fn [{:keys [method address headers body] :as request}]
                 (when (= "PUT" method)
                   (swap! seen
                          conj
                          [address (first (get headers "content-type")) body]))
                 (keeping request))
               platform-file)
    (is (= {["/backup?dry_run=true" "application/json" "{\"a\":1}"]  1
            ["/backup?dry_run=true" "application/json" "{\"b\":2}"]  1
            ["/backup?dry_run=false" "application/json" "{\"a\":1}"] 1
            ["/backup?dry_run=false" "application/json" "{\"b\":2}"] 1}
           (frequencies @seen)))))

(deftest whatever-was-exported-fits
  (with-gateway keeping
    (fn [gateway]
      (let [sized #(str platform-file (str/join (repeat (* % megabyte) " ")))]
        (is (= 200 (:status (asked gateway :put "/backup" (sized 33) {}))))
        (is (= 413
               (:status (asked gateway :put "/backup" (sized 64) {}))))))))
