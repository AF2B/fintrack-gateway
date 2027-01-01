(ns fintrack.gateway.program
  "The program of the service: what it is called, and where its configuration
   is. It is the front door of the platform: it finds out who is asking and
   sends the request to the service that answers it. It keeps nothing."
  (:gen-class)
  (:require
   [fintrack.service.program :as program]))

(def service
  "The service, as a program with several of them takes it."
  {:name    "gateway"
   :summary "The front door of the platform"
   :config  "fintrack/gateway/config.edn"})

(defn -main
  "Runs the service alone.
   - arguments: the words of the command line"
  [& arguments]
  (program/start {:version "development" :services [service]} arguments))
