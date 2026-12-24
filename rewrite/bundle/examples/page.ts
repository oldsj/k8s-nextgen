// One page at one address, for whoever is signed in and has a role in this tenant.
const page = workload("page", {
  image: "docker.io/library/busybox:1.37",
  command: ["sh", "-c", "mkdir -p /www && echo 'It works.' > /www/index.html && exec httpd -f -p 8080 -h /www"],
  ports: [{ port: 8080 }],
});

// The cluster signs the certificate itself: a browser warns until its device trusts the cluster's root.
route("page", { host: "page.home.internal", to: page, port: 8080, certificate: "cluster" });
