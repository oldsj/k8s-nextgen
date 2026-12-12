// Lists the links of links.json under the page's heading.
fetch("links.json")
  .then((r) => r.json())
  .then((links) => {
    const ul = document.getElementById("links");
    for (const l of links) {
      const li = document.createElement("li");
      const a = document.createElement("a");
      a.href = l.href;
      a.textContent = l.name;
      li.appendChild(a);
      ul.appendChild(li);
    }
  });
