# Naloga 11 – Presoja rezultatov SonarQube in pogoji kakovosti

Quizio je spletna aplikacija za reševanje kvizov. Zaledje je napisano v jeziku Go, uporabniški vmesnik v TypeScriptu (Next.js). Kodo ob vsaki spremembi samodejno pregleda SonarQube, orodje, ki brez zagona programa išče napake in meri lastnosti kode. Postavitev je opisana v [nalogi 10](../../ZK_naloga10/patrik/POROCILO.md), tu pa so presojeni rezultati [zadnje analize](https://github.com/ismarM/quizio/actions/runs/50507711188).

## 1. Rezultati analize

Pregledanih je bilo 14.854 vrstic kode.

| Kaj SonarQube preverja | Rezultat |
|---|---|
| **Napake** – koda, ki verjetno deluje narobe | 0 |
| **Ranljivosti** – koda, ki jo lahko izkoristi napadalec | 0 |
| **Pomanjkljiva koda** (*code smells*) – koda deluje, a je slabo napisana ali težja za vzdrževanje | 9 mest, ocenjen čas popravila 51 minut |
| **Podvajanje** – delež vrstic, ki se ponovijo drugje v kodi | 5,2 % |
| **Kompleksnost** – število možnih poti skozi funkcijo; vsak `if` ali zanka doda eno | povprečno 2,4 na funkcijo; do 10 velja za enostavno |
| **Pokritost** – delež kode, ki jo izvedejo samodejni testi | 12,5 % zaledja; uporabniški vmesnik testov nima in ni vštet |

Največja slabost projekta je pokritost: večina zaledja nima testov, zato napake v njej ne bi opazili.

## 2. Presoja treh ugotovitev

Izbrane so tri izmed devetih najdenih pomanjkljivosti.

### Kartica kviza je označena kot povezava – dejanska težava

[`AdminQuizBrowser.tsx:322`](https://github.com/ismarM/quizio/blob/1a43ad8/next/src/components/admin/AdminQuizBrowser.tsx#L322): »Non-interactive elements should not be assigned interactive roles.«

Na skrbniškem seznamu je vsaka kartica kviza element `<article role="link">`, torej navaden del strani, ki se le predstavlja kot povezava. V njej so še gumbi za objavo, urejanje in arhiviranje. Bralnik zaslona zato slepemu uporabniku napove eno povezavo, v kateri so skriti drugi gumbi. Kartice tudi ni mogoče odpreti v novem zavihku. Pravilna rešitev je prava povezava na naslovu kviza.

### Počasen regularni izraz – dejanska težava, majhno tveganje

[`generate-questions/route.ts:155`](https://github.com/ismarM/quizio/blob/1a43ad8/next/src/app/api/ai/generate-questions/route.ts#L155): »Simplify this regular expression to reduce its runtime …«

Izraz `/\s*```$/` z odgovora umetne inteligence odstrani zaključno oznako. Pri dolgem nizu presledkov čas izvajanja hitro naraste: v preizkusu je 16.000 presledkov trajalo 0,2 s, 65.000 pa že 3,2 s. SonarQube ima torej prav. Zloraba je malo verjetna, ker lahko funkcijo uporablja samo skrbnik, dolžina odgovora pa je omejena. Popravek je preprost: presledke najprej odstrani `trim()`.

### `isNaN` namesto `Number.isNaN` – lažni alarm

[`quizzes/[id]/page.tsx:30`](https://github.com/ismarM/quizio/blob/1a43ad8/next/src/app/quizzes/%5Bid%5D/page.tsx#L30): »Prefer `Number.isNaN` over `isNaN`.«

Funkciji preverita, ali vrednost ni veljavno število. Razlikujeta se samo, če dobita nekaj, kar ni številskega tipa, na primer besedilo. Tu je vrednost tik pred tem že pretvorjena v število (`const quizId = Number(id)`), zato obe vedno vrneta enak rezultat. Zamenjava bi bila le slogovna.

## 3. Pogoji kakovosti (quality gate)

Quality gate je seznam pogojev, ki jih mora koda izpolniti. Če kateri ni izpolnjen, preverjanje v GitHubu pade.

### Privzeti nabor »Sonar way«

SonarQube privzeto uporablja nabor »Sonar way« s [štirimi pogoji](https://docs.sonarsource.com/sonarqube-community-build/quality-standards-administration/managing-quality-gates/introduction-to-quality-gates):

- nobene nove težave,
- pregledana vsa nova varnostno občutljiva mesta,
- pokritost nove kode s testi vsaj 80 %,
- največ 3 % podvojenih vrstic v novi kodi.

Vsi veljajo samo za **novo kodo**, torej za spremembe od prejšnje analize.

### Nabor projekta

Quizio namesto »Sonar way« uporablja lasten nabor z imenom »Quizio«. Privzeti pogoji so v njem ostali nespremenjeni, vendar v našem okolju ne preverijo ničesar: SonarQube se za vsako analizo postavi na novo, prejšnje analize ne pozna in zato ne ve, katera koda je nova. Samo s privzetimi pogoji bi preverjanje vedno uspelo.

Zato je dodanih pet pogojev, ki veljajo za **celotno kodo**. Prvi trije uporabljajo ocene SonarQube od A (najboljše) do E (najslabše).

| Dodani pogoj | Zadnja analiza | Izpolnjen | Zakaj tak prag |
|---|---|---|---|
| Varnost: ocena A | A | da | A pomeni, da ni nobene ranljivosti. Izjem pri varnosti ne dopuščamo. |
| Zanesljivost: vsaj ocena C | A | da | Manjše in srednje napake dela ne ustavijo, hude ga. |
| Vzdrževalnost: ocena A | A | da | Popravilo pomanjkljive kode sme zahtevati največ 5 % časa, ocenjenega za razvoj celotne kode. |
| Podvajanje: največ 10 % | 5,2 % | da | Obstoječa koda že presega privzete 3 %. Prag preprečuje, da bi se podvajanje močno povečalo. |
| Pokritost zaledja: vsaj 10 % | 12,5 % | da | Privzetih 80 % bi preverjanje takoj ustavilo. Prag preprečuje, da bi pokritost občutno padla. |

Projekt torej **izpolnjuje vse pogoje svojega nabora**. Privzetih pragov na celotni kodi ne bi dosegel: ima 9 težav namesto nobene, 12,5 % pokritost namesto 80 % in 5,2 % podvajanja namesto 3 %. Uspešno preverjanje zato pomeni, da projekt nima hudih napak in ranljivosti, ki bi jih SonarQube zaznal, ne pa, da je koda dobro testirana.

### Možne spremembe nabora

Projekt nekatere pogoje izpolnjuje z veliko rezerve, zato preverjanje manjših poslabšanj ne bi zaznalo. Smiselne bi bile naslednje spremembe:

| Pogoj | Zdaj | Predlog | Zakaj |
|---|---|---|---|
| Zanesljivost | vsaj C | A | SonarQube trenutno ne najde nobene napake, sedanji prag pa bi dovolil nove, tudi srednje hude. |
| Skupno število težav (nov pogoj) | – | največ 9, po popravkih 0 | Ocena vzdrževalnosti je preohlapna: A dovoljuje približno 371 ur popravil, projekt jih potrebuje za 51 minut. Nov pogoj bi zaznal že eno dodatno težavo. |
| Podvajanje | največ 10 % | največ 6 % | Podvajanje bi se zdaj lahko skoraj podvojilo, preden bi preverjanje padlo. |
| Pokritost zaledja | vsaj 10 % | vsaj 12 %, nato postopno več | Prag naj bo tik pod doseženo vrednostjo in naj raste z novimi testi. |

Pogoj za varnost bi ostal enak, ker je že najstrožji. Če bi SonarQube tekel na stalnem strežniku, ki si zapomni prejšnje analize, bi začeli delovati tudi privzeti pogoji za novo kodo. Ti so za projekt najprimernejši: nova koda bi morala imeti 80 % pokritost, stare pa ne bi bilo treba popraviti naenkrat.
