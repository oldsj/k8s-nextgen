(() => {
  // base.ts
  var webService = {
    priority: "standard",
    memory: "768Mi"
  };
  var dbCreds = secret("db-creds");
  var ledger = workload("ledger", {
    ...webService,
    image: "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"
  });
  var api = workload("api", {
    ...webService,
    image: "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
    replicas: 3,
    memory: "1Gi",
    env: {
      DB_PASSWORD: dbCreds.key("password"),
      LOG_LEVEL: "info"
    },
    calls: [ledger]
  });

  // prod.ts
  override(ledger, { replicas: Math.max(ledger.fields.replicas, 3) });
  override(api, { replicas: Math.max(api.fields.replicas, 3) });
})();
//# sourceMappingURL=data:application/json;base64,ewogICJ2ZXJzaW9uIjogMywKICAic291cmNlcyI6IFsiYmFzZS50cyIsICJwcm9kLnRzIl0sCiAgIm1hcHBpbmdzIjogIjs7QUFLQSxNQUFNLGFBQWE7QUFBQSxJQUNqQixVQUFVO0FBQUEsSUFDVixRQUFRO0FBQUEsRUFDVjtBQUVPLE1BQU0sVUFBVSxPQUFPLFVBQVU7QUFFakMsTUFBTSxTQUFTLFNBQVMsVUFBVTtBQUFBLElBQ3ZDLEdBQUc7QUFBQSxJQUNILE9BQU87QUFBQSxFQUNULENBQUM7QUFFTSxNQUFNLE1BQU0sU0FBUyxPQUFPO0FBQUEsSUFDakMsR0FBRztBQUFBLElBQ0gsT0FBTztBQUFBLElBQ1AsVUFBVTtBQUFBLElBQ1YsUUFBUTtBQUFBLElBQ1IsS0FBSztBQUFBLE1BQ0gsYUFBYSxRQUFRLElBQUksVUFBVTtBQUFBLE1BQ25DLFdBQVc7QUFBQSxJQUNiO0FBQUEsSUFDQSxPQUFPLENBQUMsTUFBTTtBQUFBLEVBQ2hCLENBQUM7OztBQ3ZCRCxXQUFTLFFBQVEsRUFBRSxVQUFVLEtBQUssSUFBSSxPQUFPLE9BQU8sVUFBVSxDQUFDLEVBQUUsQ0FBQztBQUNsRSxXQUFTLEtBQUssRUFBRSxVQUFVLEtBQUssSUFBSSxJQUFJLE9BQU8sVUFBVSxDQUFDLEVBQUUsQ0FBQzsiLAogICJuYW1lcyI6IFtdCn0K
