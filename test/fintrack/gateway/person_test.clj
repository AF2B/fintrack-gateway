(ns fintrack.gateway.person-test
  (:require
   [borba.railway :as railway]
   [clojure.string :as str]
   [clojure.test :refer [are deftest is testing]]
   [fintrack.gateway.person :as person]))

(defn- with-email
  [email]
  {person/email-header email})

(defn- signed-in
  [email]
  (railway/unwrap (person/identify :proxy (with-email email))))

(defn- owner
  [email]
  (:owner (signed-in email)))

(deftest who-signed-in
  (testing "an owner never changes"
    (is (= #uuid "3de17e8e-dd97-5d2d-aa21-59772e9ca819"
           (owner "ana@example.com"))))
  (testing "an address is the same in any letters"
    (is (= (signed-in "ana@example.com") (signed-in " Ana@Example.com "))))
  (testing "each address has its own data"
    (is (not= (owner "ana@example.com") (owner "bia@example.com")))))

(deftest the-login-proxy-did-not-tell-who-it-is
  (are [headers] (= (railway/failure :not-signed-in)
                    (person/identify :proxy headers))
    {}
    (with-email "")
    (with-email "local")
    ;; Two headers arrive as one, with a comma.
    (with-email "ana@example.com,bia@example.com")
    (with-email "ana@example.com, bia@example.com")))

(deftest who-never-signs-in
  (let [only (railway/unwrap
              (person/identify :single
                               (assoc (with-email "ana@example.com")
                                      "host"
                                      "localhost")))]
    (is (= "" (:email only)))
    (is (not= (owner "ana@example.com") (:owner only)))))

(deftest names-of-this-machine
  (are [host] (railway/right? (person/identify :single {"host" host}))
    "localhost"
    "LOCALHOST:8000"
    "localhost.:8000"
    "fintrack.localhost"
    "127.0.0.1:8000"
    "[::1]:8000"
    "::1"))

(deftest names-that-anyone-can-register
  (are [host] (= (railway/failure :another-host)
                 (person/identify :single {"host" host}))
    nil
    "evil.example"
    "evil.example:8000"
    "localhost.evil.example"
    "evillocalhost"
    "127.0.0.1.evil.example"
    ""))

(deftest everybody-uses-the-data-of-the-holder
  (let [families (person/parse-families
                  (str "Ana@example.com, bia@example.com\r\n\n"
                       " caio@example.com davi@example.com eva@example.com\n"))
        joined   #(:owner (person/join families (signed-in %)))]
    (is (= (owner "ana@example.com") (joined "ana@example.com")))
    (is (= (owner "ana@example.com") (joined "BIA@example.com")))
    (is (= (owner "caio@example.com") (joined "eva@example.com")))
    (is (= (owner "fabio@example.com") (joined "fabio@example.com")))))

(deftest who-is-in-a-family-keeps-their-address
  (let [families (person/parse-families "ana@example.com,bia@example.com")
        bia      (signed-in "bia@example.com")]
    (is (= ["bia@example.com" true]
           ((juxt :email :shared?) (person/join families bia))))
    (is (= bia (person/join {} bia)))))

(deftest a-family-that-makes-no-sense
  (are [line written] (let [failure (railway/unwrap
                                     (person/parse-families written))]
                        (is (= {:error :invalid-family :line line} failure))
                        (not (str/includes? (str failure) "@")))
    1 "ana@example.com"
    1 "ana@example.com,bia"
    1 "ana,bia@example.com"
    1 "ana@example.com,ANA@example.com"
    2 "ana@example.com,bia@example.com\ncaio@example.com,bia@example.com"))
