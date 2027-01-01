// Native disclosure keeps the app links available without JavaScript.
const appsMenu = document.getElementById("appsMenu");
if (appsMenu instanceof HTMLDetailsElement) {
	document.addEventListener("click", (event) => {
		if (event.target instanceof Node && !appsMenu.contains(event.target)) {
			appsMenu.open = false;
		}
	});
	appsMenu.addEventListener("keydown", (event) => {
		if (event.key === "Escape" && appsMenu.open) {
			appsMenu.open = false;
			appsMenu.querySelector("summary").focus();
		}
	});
	appsMenu.addEventListener("focusout", (event) => {
		// Safari can blur the summary without focusing a tapped link. Keep it
		// visible until the click, unless focus has a known outside destination.
		if (event.relatedTarget instanceof Node && !appsMenu.contains(event.relatedTarget)) {
			appsMenu.open = false;
		}
	});
}

// Desktop and mobile share the same links. With no dialog support the
// index stays in the document, just as it does without JavaScript.
const sidebar = document.querySelector(".sidebar");
const docs = document.getElementById("docsNav");
const drawer = document.getElementById("docsDrawer");
const browse = document.getElementById("docsNavToggle");

function revealCurrent(scroller) {
	const current = docs.querySelector(".is-current");
	if (!current) return;
	const top = current.getBoundingClientRect().top - scroller.getBoundingClientRect().top;
	scroller.scrollTop += top - scroller.clientHeight / 3;
}

if (drawer.showModal) {
	const narrow = matchMedia("(max-width: 52rem)");
	const placeIndex = () => {
		browse.hidden = !narrow.matches;
		sidebar.hidden = narrow.matches;
		if (narrow.matches) {
			drawer.append(docs);
		} else {
			drawer.close();
			sidebar.append(docs);
			revealCurrent(sidebar);
		}
	};
	browse.addEventListener("click", () => {
		drawer.showModal();
		revealCurrent(docs);
	});
	drawer.addEventListener("click", (event) => {
		if (event.target === drawer || event.target.closest("button, a")) drawer.close();
	});
	narrow.addEventListener("change", placeIndex);
	placeIndex();
} else {
	revealCurrent(sidebar);
}
