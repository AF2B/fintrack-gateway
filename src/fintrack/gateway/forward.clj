(ns fintrack.gateway.forward
  "Sends a request to the service that answers it, and its answer back, without
   keeping either one in the memory."
  (:require
   [borba.handlers.registry :as registry]
   [clojure.string :as str]
   [fintrack.gateway.door :as door]
   [fintrack.gateway.person :as person]
   [fintrack.service.http :as http]
   [fintrack.service.log :as log]
   [fintrack.service.problem :as problem]
   [integrant.core :as ig])
  (:import
   (java.io FilterInputStream IOException InputStream)
   (java.net URI)
   (java.net.http HttpClient HttpClient$Redirect HttpClient$Version HttpRequest
                  HttpRequest$BodyPublisher HttpRequest$BodyPublishers
                  HttpRequest$Builder HttpResponse HttpResponse$BodyHandlers)
   (java.time Duration)
   (java.util.concurrent.atomic AtomicLong)
   (java.util.function Supplier)))

(set! *warn-on-reflection* true)

(def service-unavailable
  "A service behind the gateway failed."
  (problem/problem 502 "service_unavailable" "A service does not answer"))

(def ^:private max-body-bytes
  "Fits the largest file that a person sends. Each service has a lower limit for
   everything else."
  (* 32 1024 1024))

(def ^:private answer-limit
  "A report is the slowest answer."
  (Duration/ofSeconds 45))

(def ^:private connect-limit (Duration/ofSeconds 5))

;; Headers

(def ^:private of-connection
  "The headers that RFC 9110 defines for a single connection."
  #{"connection" "keep-alive" "proxy-authenticate" "proxy-authorization"
    "proxy-connection" "te" "trailer" "transfer-encoding" "upgrade"})

(def ^:private kept-from-services
  "What a service may not know: the session of the person, what only matters to
   the gateway, and an owner that the caller made up."
  #{"authorization" "cookie" "host" "content-length" "accept-encoding" "expect"
    "forwarded" http/owner-header http/request-id-header person/email-header})

(defn- forwarded?
  [header]
  (not (or (of-connection header)
           (kept-from-services header)
           (str/starts-with? header "x-forwarded-"))))

(defn- returned?
  "The gateway already sets its own identifier, and keeps nothing in the way."
  [header]
  (not (or (of-connection header)
           (#{http/request-id-header "cache-control"} header))))

;; The request

(defn- limited
  "Returns a stream that counts what passes, and breaks above the limit."
  ^InputStream [^InputStream content ^AtomicLong passed]
  (let [count! (fn [size]
                 (when (and (pos? (long size))
                            (> (.addAndGet passed (long size))
                               (long max-body-bytes)))
                   (throw (IOException. "the body is too large"))))]
    (proxy [FilterInputStream] [content]
      (read
        ([]
         (let [letter (.read content)]
           (count! (if (neg? letter) 0 1))
           letter))
        ([buffer]
         (let [size (.read content ^bytes buffer)]
           (count! size)
           size))
        ([buffer start length]
         (let [size (.read content ^bytes buffer (int start) (int length))]
           (count! size)
           size))))))

(defn- publisher
  "Returns what sends the body of a request. The service learns its size when
   the caller told it."
  ^HttpRequest$BodyPublisher [{:keys [^InputStream body]} declared passed]
  (if (or (nil? body) (= 0 declared))
    (HttpRequest$BodyPublishers/noBody)
    (let [sending (HttpRequest$BodyPublishers/ofInputStream
                   (reify Supplier
                     (get [_] (limited body passed))))]
      (if declared
        (HttpRequest$BodyPublishers/fromPublisher sending (long declared))
        sending))))

(defn- outgoing
  "Returns the request for a service. It learns who owns the data, and nothing
   else about the person."
  ^HttpRequest [address {:keys [request header-params owner request-id]} passed]
  (let [{:keys [uri query-string request-method]} request

        declared (some-> (get header-params "content-length") parse-long)
        chunked? (contains? header-params "transfer-encoding")
        builder  (HttpRequest/newBuilder
                  (URI/create (str address
                                   uri
                                   (when query-string
                                     (str "?" query-string)))))]
    (doseq [[header value] (-> (into {}
                                     (filter (comp forwarded? key))
                                     header-params)
                               (assoc http/owner-header (str owner)
                                      http/request-id-header request-id))]
      (.header ^HttpRequest$Builder builder header value))
    (-> builder
        (.timeout answer-limit)
        (.method (str/upper-case (name request-method))
                 (publisher request
                            (if chunked? nil (or declared 0))
                            passed))
        (.build))))

;; The answer

(defn- as-the-server-knows
  "The server only finds the media type of an answer under this name: without
   it, every answer would be a file of an unknown type."
  [header]
  (if (= "content-type" header) "Content-Type" header))

(defn- incoming
  [^HttpResponse answer]
  {:status  (.statusCode answer)
   :headers (-> (into {}
                      (comp (filter (comp returned? key))
                            (map (fn [[header values]]
                                   [(as-the-server-knows header)
                                    (str/join ", " values)])))
                      (.map (.headers answer)))
                (assoc "Cache-Control" "no-store"))
   :body    (.body answer)})

(defn- failed
  "Returns the refusal of a request whose service did not answer, or whose body
   was too large."
  [^IOException failure
   ^AtomicLong passed
   request-id]
  (if (> (.get passed) (long max-body-bytes))
    (problem/refuse problem/too-large)
    (do (log/error "a service does not answer"
                   {:request-id request-id
                    :error      (str (class failure) ": "
                                     (ex-message failure))})
        (problem/refuse service-unavailable))))

(defn- forward
  [{:keys [^HttpClient http addresses]}
   service
   request]
  (let [passed (AtomicLong.)]
    (try
      (incoming (.send http
                       (outgoing (get addresses service) request passed)
                       (HttpResponse$BodyHandlers/ofInputStream)))
      (catch IOException failure
        (failed failure passed (:request-id request))))))

(def ^:private services [:ledger :goals :reporting :coupons])

(defn- handler-key
  [service]
  (keyword "gateway.forward" (name service)))

(doseq [service services]
  (defmethod registry/handler-body (handler-key service)
    [_]
    {:kind :stream :max-body-bytes max-body-bytes})

  (defmethod registry/handler (handler-key service)
    [_ {:keys [forwarder]}]
    (door/signed-in #(forward forwarder service %))))

;; The components

(defmethod ig/init-key :fintrack.gateway/forwarder
  [_ addresses]
  {:addresses addresses
   :http      (-> (HttpClient/newBuilder)
                  (.version HttpClient$Version/HTTP_1_1)
                  (.followRedirects HttpClient$Redirect/NEVER)
                  (.connectTimeout connect-limit)
                  (.build))})

(defmethod ig/halt-key! :fintrack.gateway/forwarder
  [_ {:keys [^HttpClient http]}]
  (.shutdownNow http))

(def ^:private methods-of-a-service [:get :post :put :patch :delete :head])

(defn- routes-of
  "Returns the routes of everything that starts with a name."
  [service start]
  (for [[path form] [[(str "/" start) "whole"]
                     [(str "/" start "/*inside") "inside"]]
        method      methods-of-a-service]
    [path
     method
     (handler-key service)
     {:name (keyword (str "gateway.forward." start)
                     (str (name method) "-" form))}]))

(defmethod ig/init-key :fintrack.gateway/forwarded-routes
  [_ starts]
  (into [["/healthz" :get :health/alive]
         ["/readyz" :get :health/ready]
         ["/session" :get :gateway.own/session]
         ["/backup" :get :gateway.own/export]
         ["/backup" :put :gateway.own/restore]]
        (mapcat (fn [[service names]]
                  (mapcat #(routes-of service %) names)))
        starts))
