// Offline world clock city catalog payload and IANA fallback table emitted by scripts/generate-world-clock-data.py.
// Timezone fallback metadata derives from Public Domain tzdb zone.tab.

nonisolated extension WorldClockCatalog {
    /// Packed table of 319 curated cities followed by 260 `#IANA` fallback rows, decoded once lazily.
    static let packedCatalog: StaticString = """
    new-york|New York|United States|US|America/New_York|4071|-7401|NYC,Manhattan,EST,EDT,ET
    san-francisco|San Francisco|United States|US|America/Los_Angeles|3777|-12242|SF,Bay Area,PST,PDT,PT
    los-angeles|Los Angeles|United States|US|America/Los_Angeles|3405|-11824|LA,Hollywood,PST,PDT,PT
    chicago|Chicago|United States|US|America/Chicago|4188|-8763|CHI,CST,CDT,CT
    denver|Denver|United States|US|America/Denver|3974|-10499|DEN,MST,MDT,MT
    seattle|Seattle|United States|US|America/Los_Angeles|4761|-12233|SEA,PST,PDT
    austin|Austin|United States|US|America/Chicago|3027|-9774|AUS,Texas,CST,CDT
    boston|Boston|United States|US|America/New_York|4236|-7106|BOS,EST,EDT
    washington|Washington|United States|US|America/New_York|3891|-7704|DC,Washington DC,EST,EDT
    miami|Miami|United States|US|America/New_York|2576|-8019|MIA,EST,EDT
    atlanta|Atlanta|United States|US|America/New_York|3375|-8439|ATL,EST,EDT
    philadelphia|Philadelphia|United States|US|America/New_York|3995|-7517|PHL,Philly,EST,EDT
    detroit|Detroit|United States|US|America/Detroit|4233|-8305|DTW,EST,EDT
    dallas|Dallas|United States|US|America/Chicago|3278|-9680|DFW,CST,CDT
    houston|Houston|United States|US|America/Chicago|2976|-9537|IAH,CST,CDT
    minneapolis|Minneapolis|United States|US|America/Chicago|4498|-9327|MSP,CST,CDT
    phoenix|Phoenix|United States|US|America/Phoenix|3345|-11207|PHX,Arizona,MST
    las-vegas|Las Vegas|United States|US|America/Los_Angeles|3617|-11514|LAS,Vegas,PST,PDT
    san-diego|San Diego|United States|US|America/Los_Angeles|3272|-11716|SAN,PST,PDT
    portland|Portland|United States|US|America/Los_Angeles|4552|-12268|PDX,Oregon,PST,PDT
    salt-lake-city|Salt Lake City|United States|US|America/Denver|4076|-11189|SLC,Utah,MST,MDT
    nashville|Nashville|United States|US|America/Chicago|3616|-8678|BNA
    new-orleans|New Orleans|United States|US|America/Chicago|2995|-9007|MSY
    charlotte|Charlotte|United States|US|America/New_York|3523|-8084|CLT
    indianapolis|Indianapolis|United States|US|America/Indiana/Indianapolis|3977|-8616|IND
    boise|Boise|United States|US|America/Boise|4362|-11621|BOI
    anchorage|Anchorage|United States|US|America/Anchorage|6122|-14990|ANC,Alaska,AKST,AKDT
    honolulu|Honolulu|United States|US|Pacific/Honolulu|2131|-15786|HNL,Hawaii,HST
    adak|Adak|United States|US|America/Adak|5188|-17666|ADK,Aleutian,HST,HDT
    toronto|Toronto|Canada|CA|America/Toronto|4365|-7938|YYZ,Ontario,EST,EDT
    vancouver|Vancouver|Canada|CA|America/Vancouver|4928|-12312|YVR,PST,PDT
    montreal|Montreal|Canada|CA|America/Toronto|4550|-7357|YUL,Montréal,Quebec
    ottawa|Ottawa|Canada|CA|America/Toronto|4542|-7570|YOW,Canada
    calgary|Calgary|Canada|CA|America/Edmonton|5104|-11407|YYC,Alberta,MST,MDT
    edmonton|Edmonton|Canada|CA|America/Edmonton|5354|-11349|YEG,Alberta
    winnipeg|Winnipeg|Canada|CA|America/Winnipeg|4990|-9714|YWG,Manitoba,CST,CDT
    regina|Regina|Canada|CA|America/Regina|5045|-10462|YQR,Saskatchewan
    halifax|Halifax|Canada|CA|America/Halifax|4465|-6357|YHZ,Nova Scotia,AST,ADT
    st-johns|St. John's|Canada|CA|America/St_Johns|4756|-5271|YYT,Newfoundland,NST,NDT
    saint-pierre|Saint-Pierre|Saint Pierre and Miquelon|PM|America/Miquelon|4678|-5618|FSP,Miquelon
    nuuk|Nuuk|Greenland|GL|America/Nuuk|6418|-5172|GOH,Godthab,Kalaallit Nunaat
    mexico-city|Mexico City|Mexico|MX|America/Mexico_City|1943|-9913|CDMX,MEX,Ciudad de Mexico
    guadalajara|Guadalajara|Mexico|MX|America/Mexico_City|2066|-10335|GDL,Jalisco
    monterrey|Monterrey|Mexico|MX|America/Monterrey|2569|-10032|MTY,Nuevo Leon
    cancun|Cancun|Mexico|MX|America/Cancun|2116|-8685|CUN,Cancún
    tijuana|Tijuana|Mexico|MX|America/Tijuana|3251|-11704|TIJ,Baja California
    havana|Havana|Cuba|CU|America/Havana|2311|-8237|HAV,La Habana
    nassau|Nassau|Bahamas|BS|America/Nassau|2504|-7735|NAS
    kingston|Kingston|Jamaica|JM|America/Jamaica|1800|-7679|KIN
    san-juan|San Juan|Puerto Rico|PR|America/Puerto_Rico|1847|-6611|SJU
    santo-domingo|Santo Domingo|Dominican Republic|DO|America/Santo_Domingo|1849|-6993|SDQ
    port-au-prince|Port-au-Prince|Haiti|HT|America/Port-au-Prince|1854|-7234|PAP
    guatemala-city|Guatemala City|Guatemala|GT|America/Guatemala|1463|-9051|GUA
    san-salvador|San Salvador|El Salvador|SV|America/El_Salvador|1369|-8922|SAL
    tegucigalpa|Tegucigalpa|Honduras|HN|America/Tegucigalpa|1407|-8719|TGU
    managua|Managua|Nicaragua|NI|America/Managua|1211|-8624|MGA
    san-jose|San José|Costa Rica|CR|America/Costa_Rica|993|-8409|SJO,San Jose
    panama-city|Panama City|Panama|PA|America/Panama|898|-7952|PTY,Ciudad de Panama
    bridgetown|Bridgetown|Barbados|BB|America/Barbados|1310|-5962|BGI
    port-of-spain|Port of Spain|Trinidad and Tobago|TT|America/Port_of_Spain|1066|-6151|POS
    sao-paulo|São Paulo|Brazil|BR|America/Sao_Paulo|-2355|-4663|GRU,Sao Paulo,BRT
    rio-de-janeiro|Rio de Janeiro|Brazil|BR|America/Sao_Paulo|-2291|-4317|GIG,Rio
    brasilia|Brasília|Brazil|BR|America/Sao_Paulo|-1579|-4788|BSB,Brasilia
    belo-horizonte|Belo Horizonte|Brazil|BR|America/Sao_Paulo|-1992|-4394|CNF
    porto-alegre|Porto Alegre|Brazil|BR|America/Sao_Paulo|-3003|-5122|POA
    salvador|Salvador|Brazil|BR|America/Bahia|-1297|-3850|SSA,Bahia
    recife|Recife|Brazil|BR|America/Recife|-805|-3488|REC
    fortaleza|Fortaleza|Brazil|BR|America/Fortaleza|-373|-3853|FOR,Ceara
    manaus|Manaus|Brazil|BR|America/Manaus|-312|-6002|MAO,Amazonas
    fernando-de-noronha|Fernando de Noronha|Brazil|BR|America/Noronha|-385|-3242|FEN,Noronha
    buenos-aires|Buenos Aires|Argentina|AR|America/Argentina/Buenos_Aires|-3460|-5838|EZE,ART
    cordoba|Córdoba|Argentina|AR|America/Argentina/Cordoba|-3142|-6419|COR,Cordoba
    mendoza|Mendoza|Argentina|AR|America/Argentina/Mendoza|-3289|-6885|MDZ
    santiago|Santiago|Chile|CL|America/Santiago|-3345|-7067|SCL,CLT
    hanga-roa|Hanga Roa|Chile|CL|Pacific/Easter|-2715|-10943|IPC,Easter Island,Rapa Nui
    bogota|Bogotá|Colombia|CO|America/Bogota|471|-7407|BOG,Bogota,COT
    medellin|Medellín|Colombia|CO|America/Bogota|624|-7558|MDE,Medellin
    cali|Cali|Colombia|CO|America/Bogota|345|-7653|CLO
    lima|Lima|Peru|PE|America/Lima|-1205|-7704|LIM,PET
    quito|Quito|Ecuador|EC|America/Guayaquil|-18|-7847|UIO,Ecuador
    guayaquil|Guayaquil|Ecuador|EC|America/Guayaquil|-219|-7989|GYE
    caracas|Caracas|Venezuela|VE|America/Caracas|1048|-6690|CCS,VET
    la-paz|La Paz|Bolivia|BO|America/La_Paz|-1650|-6815|LPB,BOT
    asuncion|Asunción|Paraguay|PY|America/Asuncion|-2526|-5758|ASU,Asuncion
    montevideo|Montevideo|Uruguay|UY|America/Montevideo|-3490|-5616|MVD,UYT
    georgetown|Georgetown|Guyana|GY|America/Guyana|680|-5816|GEO
    paramaribo|Paramaribo|Suriname|SR|America/Paramaribo|585|-5520|PBM
    cayenne|Cayenne|French Guiana|GF|America/Cayenne|492|-5231|CAY
    stanley|Stanley|Falkland Islands|FK|Atlantic/Stanley|-5170|-5785|MPN
    troll|Troll|Antarctica|AQ|Antarctica/Troll|-7201|253|Antarctica
    london|London|United Kingdom|GB|Europe/London|5151|-13|LHR,UK,Britain,England,UTC,GMT,BST
    edinburgh|Edinburgh|United Kingdom|GB|Europe/London|5595|-319|EDI,Scotland,UK
    manchester|Manchester|United Kingdom|GB|Europe/London|5348|-224|MAN,UK
    birmingham|Birmingham|United Kingdom|GB|Europe/London|5249|-190|BHX,UK
    glasgow|Glasgow|United Kingdom|GB|Europe/London|5586|-425|GLA,Scotland
    dublin|Dublin|Ireland|IE|Europe/Dublin|5335|-626|DUB,IST,Ireland
    reykjavik|Reykjavik|Iceland|IS|Atlantic/Reykjavik|6415|-2194|KEF,Reykjavík,UTC,GMT
    lisbon|Lisbon|Portugal|PT|Europe/Lisbon|3872|-914|LIS,Lisboa,WET,WEST
    porto|Porto|Portugal|PT|Europe/Lisbon|4116|-863|OPO,Oporto
    ponta-delgada|Ponta Delgada|Portugal|PT|Atlantic/Azores|3774|-2567|PDL,Azores,AZOT
    paris|Paris|France|FR|Europe/Paris|4886|235|CDG,CET,CEST
    lyon|Lyon|France|FR|Europe/Paris|4576|484|LYS
    marseille|Marseille|France|FR|Europe/Paris|4330|537|MRS
    nice|Nice|France|FR|Europe/Paris|4371|726|NCE
    madrid|Madrid|Spain|ES|Europe/Madrid|4042|-370|MAD,CET,CEST
    barcelona|Barcelona|Spain|ES|Europe/Madrid|4139|217|BCN,Catalonia
    valencia|Valencia|Spain|ES|Europe/Madrid|3947|-38|VLC
    seville|Seville|Spain|ES|Europe/Madrid|3739|-598|SVQ,Sevilla
    las-palmas|Las Palmas|Spain|ES|Atlantic/Canary|2812|-1543|LPA,Canary Islands
    amsterdam|Amsterdam|Netherlands|NL|Europe/Amsterdam|5237|490|AMS,Holland,CET,CEST
    rotterdam|Rotterdam|Netherlands|NL|Europe/Amsterdam|5192|448|RTM
    brussels|Brussels|Belgium|BE|Europe/Brussels|5085|435|BRU,Bruxelles,CET
    luxembourg|Luxembourg|Luxembourg|LU|Europe/Luxembourg|4961|613|LUX
    zurich|Zurich|Switzerland|CH|Europe/Zurich|4737|854|ZRH,Zürich,CET,CEST
    geneva|Geneva|Switzerland|CH|Europe/Zurich|4620|614|GVA,Genève
    basel|Basel|Switzerland|CH|Europe/Zurich|4756|759|BSL,Bâle
    berlin|Berlin|Germany|DE|Europe/Berlin|5252|1340|BER,CET,CEST
    munich|Munich|Germany|DE|Europe/Berlin|4814|1158|MUC,München
    frankfurt|Frankfurt|Germany|DE|Europe/Berlin|5011|868|FRA
    hamburg|Hamburg|Germany|DE|Europe/Berlin|5355|999|HAM
    cologne|Cologne|Germany|DE|Europe/Berlin|5094|696|CGN,Köln
    stuttgart|Stuttgart|Germany|DE|Europe/Berlin|4878|918|STR
    rome|Rome|Italy|IT|Europe/Rome|4190|1250|FCO,Roma,CET,CEST
    milan|Milan|Italy|IT|Europe/Rome|4546|919|MXP,Milano
    naples|Naples|Italy|IT|Europe/Rome|4085|1427|NAP,Napoli
    vienna|Vienna|Austria|AT|Europe/Vienna|4821|1637|VIE,Wien,CET
    prague|Prague|Czechia|CZ|Europe/Prague|5008|1444|PRG,Praha,Czech Republic
    warsaw|Warsaw|Poland|PL|Europe/Warsaw|5223|2101|WAW,Warszawa,CET
    krakow|Kraków|Poland|PL|Europe/Warsaw|5006|1994|KRK,Krakow
    gdansk|Gdańsk|Poland|PL|Europe/Warsaw|5435|1865|GDN,Gdansk
    copenhagen|Copenhagen|Denmark|DK|Europe/Copenhagen|5568|1257|CPH,Kobenhavn
    oslo|Oslo|Norway|NO|Europe/Oslo|5991|1075|OSL,CET
    bergen|Bergen|Norway|NO|Europe/Oslo|6039|532|BGO
    stockholm|Stockholm|Sweden|SE|Europe/Stockholm|5933|1807|ARN,CET
    gothenburg|Gothenburg|Sweden|SE|Europe/Stockholm|5771|1197|GOT,Göteborg
    malmo|Malmö|Sweden|SE|Europe/Stockholm|5561|1300|MMX,Malmo
    helsinki|Helsinki|Finland|FI|Europe/Helsinki|6017|2494|HEL,EET,EEST
    tallinn|Tallinn|Estonia|EE|Europe/Tallinn|5944|2475|TLL,EET
    riga|Riga|Latvia|LV|Europe/Riga|5695|2411|RIX,EET
    vilnius|Vilnius|Lithuania|LT|Europe/Vilnius|5469|2528|VNO,EET
    budapest|Budapest|Hungary|HU|Europe/Budapest|4750|1904|BUD,CET
    bratislava|Bratislava|Slovakia|SK|Europe/Bratislava|4815|1711|BTS
    ljubljana|Ljubljana|Slovenia|SI|Europe/Ljubljana|4606|1451|LJU
    zagreb|Zagreb|Croatia|HR|Europe/Zagreb|4581|1598|ZAG
    belgrade|Belgrade|Serbia|RS|Europe/Belgrade|4479|2045|BEG,Beograd
    sarajevo|Sarajevo|Bosnia and Herzegovina|BA|Europe/Sarajevo|4386|1841|SJJ
    skopje|Skopje|North Macedonia|MK|Europe/Skopje|4200|2143|SKP
    tirana|Tirana|Albania|AL|Europe/Tirane|4133|1982|TIA
    bucharest|Bucharest|Romania|RO|Europe/Bucharest|4443|2610|OTP,Bucuresti,EET
    sofia|Sofia|Bulgaria|BG|Europe/Sofia|4270|2332|SOF,EET
    athens|Athens|Greece|GR|Europe/Athens|3798|2373|ATH,EET,EEST
    thessaloniki|Thessaloniki|Greece|GR|Europe/Athens|4064|2294|SKG
    nicosia|Nicosia|Cyprus|CY|Asia/Nicosia|3519|3338|ECN,LCA
    valletta|Valletta|Malta|MT|Europe/Malta|3590|1451|MLA
    kyiv|Kyiv|Ukraine|UA|Europe/Kyiv|5045|3052|KBP,Kiev,EET
    lviv|Lviv|Ukraine|UA|Europe/Kyiv|4984|2403|LWO
    chisinau|Chișinău|Moldova|MD|Europe/Chisinau|4701|2886|KIV,Chisinau
    minsk|Minsk|Belarus|BY|Europe/Minsk|5390|2757|MSQ
    moscow|Moscow|Russia|RU|Europe/Moscow|5576|3762|SVO,MSK,Moskva
    st-petersburg|St. Petersburg|Russia|RU|Europe/Moscow|5993|3034|LED,Saint Petersburg
    kaliningrad|Kaliningrad|Russia|RU|Europe/Kaliningrad|5471|2045|KGD
    samara|Samara|Russia|RU|Europe/Samara|5320|5015|KUF
    istanbul|Istanbul|Turkey|TR|Europe/Istanbul|4101|2898|IST,SAW,İstanbul,Turkiye,Türkiye,TRT,Constantinople
    bursa|Bursa|Turkey|TR|Europe/Istanbul|4019|2906|YEI,Turkiye,Türkiye,TRT
    ankara|Ankara|Turkey|TR|Europe/Istanbul|3993|3286|ESB,Turkiye,Türkiye,TRT
    izmir|Izmir|Turkey|TR|Europe/Istanbul|3842|2714|ADB,İzmir,Turkiye,Türkiye,TRT
    dubai|Dubai|United Arab Emirates|AE|Asia/Dubai|2520|5527|DXB,UAE,GST
    abu-dhabi|Abu Dhabi|United Arab Emirates|AE|Asia/Dubai|2445|5438|AUH,UAE
    tel-aviv|Tel Aviv|Israel|IL|Asia/Jerusalem|3209|3478|TLV,Israel,IST,IDT
    jerusalem|Jerusalem|Israel|IL|Asia/Jerusalem|3177|3521|Israel
    riyadh|Riyadh|Saudi Arabia|SA|Asia/Riyadh|2471|4668|RUH,KSA
    jeddah|Jeddah|Saudi Arabia|SA|Asia/Riyadh|2149|3919|JED
    doha|Doha|Qatar|QA|Asia/Qatar|2529|5153|DOH
    kuwait-city|Kuwait City|Kuwait|KW|Asia/Kuwait|2938|4798|KWI
    manama|Manama|Bahrain|BH|Asia/Bahrain|2623|5059|BAH
    muscat|Muscat|Oman|OM|Asia/Muscat|2359|5838|MCT
    amman|Amman|Jordan|JO|Asia/Amman|3195|3593|AMM
    beirut|Beirut|Lebanon|LB|Asia/Beirut|3389|3550|BEY
    baghdad|Baghdad|Iraq|IQ|Asia/Baghdad|3331|4437|BGW
    tehran|Tehran|Iran|IR|Asia/Tehran|3569|5139|IKA,THR,IRST
    baku|Baku|Azerbaijan|AZ|Asia/Baku|4041|4987|GYD,AZT
    tbilisi|Tbilisi|Georgia|GE|Asia/Tbilisi|4172|4483|TBS,GET
    yerevan|Yerevan|Armenia|AM|Asia/Yerevan|4018|4451|EVN,AMT
    cairo|Cairo|Egypt|EG|Africa/Cairo|3004|3124|CAI,EET
    alexandria|Alexandria|Egypt|EG|Africa/Cairo|3120|2992|HBE
    casablanca|Casablanca|Morocco|MA|Africa/Casablanca|3357|-759|CMN,WET
    rabat|Rabat|Morocco|MA|Africa/Casablanca|3402|-684|RBA
    marrakesh|Marrakesh|Morocco|MA|Africa/Casablanca|3163|-798|RAK,Marrakech
    algiers|Algiers|Algeria|DZ|Africa/Algiers|3675|306|ALG,CET
    tunis|Tunis|Tunisia|TN|Africa/Tunis|3681|1018|TUN,CET
    tripoli|Tripoli|Libya|LY|Africa/Tripoli|3289|1319|TIP
    accra|Accra|Ghana|GH|Africa/Accra|560|-19|ACC,Ghana,UTC,GMT
    lagos|Lagos|Nigeria|NG|Africa/Lagos|652|338|LOS,WAT
    abuja|Abuja|Nigeria|NG|Africa/Lagos|908|740|ABV
    dakar|Dakar|Senegal|SN|Africa/Dakar|1472|-1747|DSS,GMT
    abidjan|Abidjan|Côte d'Ivoire|CI|Africa/Abidjan|536|-401|ABJ,Ivory Coast
    praia|Praia|Cabo Verde|CV|Atlantic/Cape_Verde|1493|-2351|RAI,Cape Verde,CVT
    kinshasa|Kinshasa|DR Congo|CD|Africa/Kinshasa|-444|1527|FIH
    luanda|Luanda|Angola|AO|Africa/Luanda|-884|1323|LAD
    douala|Douala|Cameroon|CM|Africa/Douala|405|977|DLA
    nairobi|Nairobi|Kenya|KE|Africa/Nairobi|-129|3682|NBO,EAT
    addis-ababa|Addis Ababa|Ethiopia|ET|Africa/Addis_Ababa|903|3874|ADD,EAT
    kampala|Kampala|Uganda|UG|Africa/Kampala|35|3258|EBB
    dar-es-salaam|Dar es Salaam|Tanzania|TZ|Africa/Dar_es_Salaam|-679|3921|DAR
    kigali|Kigali|Rwanda|RW|Africa/Kigali|-194|3006|KGL
    khartoum|Khartoum|Sudan|SD|Africa/Khartoum|1550|3256|KRT
    johannesburg|Johannesburg|South Africa|ZA|Africa/Johannesburg|-2620|2805|JNB,SAST
    cape-town|Cape Town|South Africa|ZA|Africa/Johannesburg|-3392|1842|CPT,SAST
    durban|Durban|South Africa|ZA|Africa/Johannesburg|-2986|3102|DUR
    harare|Harare|Zimbabwe|ZW|Africa/Harare|-1783|3105|HRE
    lusaka|Lusaka|Zambia|ZM|Africa/Lusaka|-1539|2832|LUN
    maputo|Maputo|Mozambique|MZ|Africa/Maputo|-2597|3257|MPM
    windhoek|Windhoek|Namibia|NA|Africa/Windhoek|-2256|1707|WDH
    gaborone|Gaborone|Botswana|BW|Africa/Gaborone|-2463|2592|GBE
    antananarivo|Antananarivo|Madagascar|MG|Indian/Antananarivo|-1888|4751|TNR
    port-louis|Port Louis|Mauritius|MU|Indian/Mauritius|-2016|5750|MRU,MUT
    victoria-seychelles|Victoria|Seychelles|SC|Indian/Mahe|-462|5545|SEZ,Mahe
    mumbai|Mumbai|India|IN|Asia/Kolkata|1908|7288|BOM,Bombay,IST
    bengaluru|Bengaluru|India|IN|Asia/Kolkata|1297|7759|BLR,Bangalore,IST
    new-delhi|New Delhi|India|IN|Asia/Kolkata|2861|7721|DEL,Delhi,IST
    chennai|Chennai|India|IN|Asia/Kolkata|1308|8027|MAA,Madras,IST
    hyderabad|Hyderabad|India|IN|Asia/Kolkata|1739|7849|HYD,IST
    kolkata|Kolkata|India|IN|Asia/Kolkata|2257|8836|CCU,Calcutta,IST
    pune|Pune|India|IN|Asia/Kolkata|1852|7386|PNQ,IST
    ahmedabad|Ahmedabad|India|IN|Asia/Kolkata|2302|7257|AMD,IST
    colombo|Colombo|Sri Lanka|LK|Asia/Colombo|693|7986|CMB
    kathmandu|Kathmandu|Nepal|NP|Asia/Kathmandu|2772|8532|KTM,Katmandu,NPT
    dhaka|Dhaka|Bangladesh|BD|Asia/Dhaka|2381|9041|DAC,BST
    thimphu|Thimphu|Bhutan|BT|Asia/Thimphu|2747|8964|PBH
    karachi|Karachi|Pakistan|PK|Asia/Karachi|2486|6700|KHI,PKT
    lahore|Lahore|Pakistan|PK|Asia/Karachi|3152|7436|LHE,PKT
    islamabad|Islamabad|Pakistan|PK|Asia/Karachi|3368|7305|ISB,PKT
    kabul|Kabul|Afghanistan|AF|Asia/Kabul|3456|6921|KBL,AFT
    male|Malé|Maldives|MV|Indian/Maldives|418|7351|MLE,Male
    tashkent|Tashkent|Uzbekistan|UZ|Asia/Tashkent|4130|6924|TAS
    almaty|Almaty|Kazakhstan|KZ|Asia/Almaty|4322|7685|ALA
    astana|Astana|Kazakhstan|KZ|Asia/Almaty|5116|7147|NQZ,Nur-Sultan
    bishkek|Bishkek|Kyrgyzstan|KG|Asia/Bishkek|4287|7457|FRU
    dushanbe|Dushanbe|Tajikistan|TJ|Asia/Dushanbe|3856|6879|DYU
    ashgabat|Ashgabat|Turkmenistan|TM|Asia/Ashgabat|3796|5833|ASB
    yekaterinburg|Yekaterinburg|Russia|RU|Asia/Yekaterinburg|5684|6060|SVX
    novosibirsk|Novosibirsk|Russia|RU|Asia/Novosibirsk|5501|8293|OVB
    irkutsk|Irkutsk|Russia|RU|Asia/Irkutsk|5229|10430|IKT
    vladivostok|Vladivostok|Russia|RU|Asia/Vladivostok|4312|13189|VVO
    yangon|Yangon|Myanmar|MM|Asia/Yangon|1684|9617|RGN,Rangoon,MMT
    cocos-islands|West Island|Cocos Islands|CC|Indian/Cocos|-1219|9683|CCK,Cocos
    bangkok|Bangkok|Thailand|TH|Asia/Bangkok|1376|10050|BKK,ICT
    phuket|Phuket|Thailand|TH|Asia/Bangkok|788|9839|HKT
    ho-chi-minh-city|Ho Chi Minh City|Vietnam|VN|Asia/Ho_Chi_Minh|1082|10663|SGN,Saigon
    hanoi|Hanoi|Vietnam|VN|Asia/Bangkok|2103|10583|HAN
    phnom-penh|Phnom Penh|Cambodia|KH|Asia/Phnom_Penh|1156|10492|PNH
    vientiane|Vientiane|Laos|LA|Asia/Vientiane|1797|10263|VTE
    jakarta|Jakarta|Indonesia|ID|Asia/Jakarta|-621|10685|CGK,WIB
    surabaya|Surabaya|Indonesia|ID|Asia/Jakarta|-725|11275|SUB
    bali|Denpasar|Indonesia|ID|Asia/Makassar|-867|11521|DPS,Bali,WITA
    makassar|Makassar|Indonesia|ID|Asia/Makassar|-515|11943|UPG,WITA
    jayapura|Jayapura|Indonesia|ID|Asia/Jayapura|-259|14067|DJJ,WIT
    singapore|Singapore|Singapore|SG|Asia/Singapore|135|10382|SIN,SGT
    kuala-lumpur|Kuala Lumpur|Malaysia|MY|Asia/Kuala_Lumpur|314|10169|KUL,KL,MYT
    bandar-seri-begawan|Bandar Seri Begawan|Brunei|BN|Asia/Brunei|490|11494|BWN
    manila|Manila|Philippines|PH|Asia/Manila|1460|12098|MNL,PHT
    cebu|Cebu City|Philippines|PH|Asia/Manila|1032|12389|CEB
    dili|Dili|Timor-Leste|TL|Asia/Dili|-856|12557|DIL
    hong-kong|Hong Kong|Hong Kong|HK|Asia/Hong_Kong|2232|11417|HKG,HKT
    macau|Macau|Macao|MO|Asia/Macau|2220|11354|MFM
    taipei|Taipei|Taiwan|TW|Asia/Taipei|2503|12157|TPE,CST
    kaohsiung|Kaohsiung|Taiwan|TW|Asia/Taipei|2263|12030|KHH
    shanghai|Shanghai|China|CN|Asia/Shanghai|3123|12147|PVG,SHA,CST
    beijing|Beijing|China|CN|Asia/Shanghai|3990|11641|PEK,PKX,Peking
    shenzhen|Shenzhen|China|CN|Asia/Shanghai|2254|11406|SZX
    guangzhou|Guangzhou|China|CN|Asia/Shanghai|2313|11326|CAN,Canton
    chengdu|Chengdu|China|CN|Asia/Shanghai|3057|10407|CTU
    hangzhou|Hangzhou|China|CN|Asia/Shanghai|3027|12016|HGH
    chongqing|Chongqing|China|CN|Asia/Shanghai|2956|10655|CKG
    urumqi|Urumqi|China|CN|Asia/Urumqi|4383|8762|URC,Ürümqi
    ulaanbaatar|Ulaanbaatar|Mongolia|MN|Asia/Ulaanbaatar|4789|10691|UBN
    tokyo|Tokyo|Japan|JP|Asia/Tokyo|3568|13977|HND,NRT,JST
    osaka|Osaka|Japan|JP|Asia/Tokyo|3469|13550|KIX,ITM,JST
    sapporo|Sapporo|Japan|JP|Asia/Tokyo|4306|14135|CTS
    fukuoka|Fukuoka|Japan|JP|Asia/Tokyo|3359|13040|FUK
    seoul|Seoul|South Korea|KR|Asia/Seoul|3757|12698|ICN,GMP,KST
    busan|Busan|South Korea|KR|Asia/Seoul|3518|12908|PUS,Pusan
    pyongyang|Pyongyang|North Korea|KP|Asia/Pyongyang|3904|12576|FNJ
    sydney|Sydney|Australia|AU|Australia/Sydney|-3387|15121|SYD,AEST,AEDT
    melbourne|Melbourne|Australia|AU|Australia/Melbourne|-3781|14496|MEL,AEST,AEDT
    brisbane|Brisbane|Australia|AU|Australia/Brisbane|-2747|15303|BNE,AEST
    perth|Perth|Australia|AU|Australia/Perth|-3195|11586|PER,AWST
    adelaide|Adelaide|Australia|AU|Australia/Adelaide|-3493|13860|ADL,ACST,ACDT
    darwin|Darwin|Australia|AU|Australia/Darwin|-1246|13084|DRW,ACST
    hobart|Hobart|Australia|AU|Australia/Hobart|-4288|14733|HBA,Tasmania
    canberra|Canberra|Australia|AU|Australia/Sydney|-3528|14913|CBR
    eucla|Eucla|Australia|AU|Australia/Eucla|-3168|12888|ACWST
    lord-howe-island|Lord Howe Island|Australia|AU|Australia/Lord_Howe|-3156|15908|LDH,LHST
    auckland|Auckland|New Zealand|NZ|Pacific/Auckland|-3685|17476|AKL,NZST,NZDT
    wellington|Wellington|New Zealand|NZ|Pacific/Auckland|-4129|17478|WLG,NZST,NZDT
    christchurch|Christchurch|New Zealand|NZ|Pacific/Auckland|-4353|17264|CHC
    chatham-islands|Waitangi|New Zealand|NZ|Pacific/Chatham|-4395|-17656|CHT,Chatham Islands,CHAST,CHADT
    suva|Suva|Fiji|FJ|Pacific/Fiji|-1814|17844|SUV,FJT
    port-moresby|Port Moresby|Papua New Guinea|PG|Pacific/Port_Moresby|-944|14718|POM
    hagatna|Hagåtña|Guam|GU|Pacific/Guam|1348|14475|GUM,Guam,ChST
    noumea|Nouméa|New Caledonia|NC|Pacific/Noumea|-2228|16646|NOU,Noumea
    honiara|Honiara|Solomon Islands|SB|Pacific/Guadalcanal|-943|15995|HIR
    port-vila|Port Vila|Vanuatu|VU|Pacific/Efate|-1773|16832|VLI
    norfolk-island|Kingston|Norfolk Island|NF|Pacific/Norfolk|-2905|16796|NLK,Norfolk
    apia|Apia|Samoa|WS|Pacific/Apia|-1385|-17175|APW
    nukualofa|Nukuʻalofa|Tonga|TO|Pacific/Tongatapu|-2114|-17520|TBU,Nukualofa
    tarawa|Tarawa|Kiribati|KI|Pacific/Tarawa|133|17298|TRW
    kiritimati|Kiritimati|Kiribati|KI|Pacific/Kiritimati|187|-15736|CXI,Christmas Island,LINT
    pago-pago|Pago Pago|American Samoa|AS|Pacific/Pago_Pago|-1428|-17070|PPG,Samoa,SST
    papeete|Papeete|French Polynesia|PF|Pacific/Tahiti|-1754|-14957|PPT,Tahiti,TAHT
    rikitea|Rikitea|French Polynesia|PF|Pacific/Gambier|-2312|-13497|GMR,Gambier
    taiohae|Taiohae|French Polynesia|PF|Pacific/Marquesas|-891|-14010|NHV,Marquesas,MART
    adamstown|Adamstown|Pitcairn Islands|PN|Pacific/Pitcairn|-2507|-13010|Pitcairn
    rarotonga|Avarua|Cook Islands|CK|Pacific/Rarotonga|-2121|-15978|RAR,Rarotonga
    alofi|Alofi|Niue|NU|Pacific/Niue|-1906|-16992|IUE,Niue
    funafuti|Funafuti|Tuvalu|TV|Pacific/Funafuti|-852|17920|FUN
    majuro|Majuro|Marshall Islands|MH|Pacific/Majuro|709|17138|MAJ
    palikir|Palikir|Micronesia|FM|Pacific/Pohnpei|692|15816|PNI,Pohnpei
    koror|Koror|Palau|PW|Pacific/Palau|734|13448|ROR
    #IANA
    Africa/Asmara|171
    Africa/Bamako|195
    Africa/Bangui|199
    Africa/Banjul|194
    Africa/Bissau|194
    Africa/Blantyre|209
    Africa/Brazzaville|197
    Africa/Bujumbura|204
    Africa/Ceuta|107
    Africa/Conakry|194
    Africa/Djibouti|201
    Africa/El_Aaiun|187
    Africa/Freetown|194
    Africa/Juba|204
    Africa/Libreville|199
    Africa/Lome|191
    Africa/Lubumbashi|210
    Africa/Malabo|199
    Africa/Maseru|208
    Africa/Mbabane|211
    Africa/Mogadishu|200
    Africa/Monrovia|195
    Africa/Ndjamena|193
    Africa/Niamey|193
    Africa/Nouakchott|194
    Africa/Ouagadougou|191
    Africa/Porto-Novo|192
    Africa/Sao_Tome|191
    America/Anguilla|49
    America/Antigua|49
    America/Araguaina|62
    America/Argentina/Catamarca|71
    America/Argentina/Jujuy|71
    America/Argentina/La_Rioja|71
    America/Argentina/Rio_Gallegos|70
    America/Argentina/Salta|71
    America/Argentina/San_Juan|72
    America/Argentina/San_Luis|72
    America/Argentina/Tucuman|71
    America/Argentina/Ushuaia|70
    America/Aruba|81
    America/Atikokan|44
    America/Bahia_Banderas|42
    America/Belem|67
    America/Belize|54
    America/Blanc-Sablon|49
    America/Boa_Vista|68
    America/Cambridge_Bay|34
    America/Campo_Grande|68
    America/Cayman|48
    America/Chihuahua|43
    America/Ciudad_Juarez|4
    America/Coyhaique|88
    America/Creston|16
    America/Cuiaba|68
    America/Curacao|81
    America/Danmarkshavn|96
    America/Dawson|16
    America/Dawson_Creek|16
    America/Dominica|58
    America/Eirunepe|78
    America/Fort_Nelson|16
    America/Glace_Bay|37
    America/Godthab|40
    America/Goose_Bay|37
    America/Grand_Turk|51
    America/Grenada|59
    America/Guadeloupe|58
    America/Hermosillo|16
    America/Indiana/Knox|3
    America/Indiana/Marengo|24
    America/Indiana/Petersburg|24
    America/Indiana/Tell_City|21
    America/Indiana/Vevay|24
    America/Indiana/Vincennes|24
    America/Indiana/Winamac|24
    America/Inuvik|34
    America/Iqaluit|31
    America/Juneau|26
    America/Kentucky/Louisville|24
    America/Kentucky/Monticello|10
    America/Kralendijk|81
    America/Lower_Princes|49
    America/Maceio|66
    America/Marigot|49
    America/Martinique|58
    America/Matamoros|14
    America/Mazatlan|16
    America/Menominee|3
    America/Merida|41
    America/Metlakatla|26
    America/Moncton|37
    America/Montreal|29
    America/Montserrat|49
    America/Nipigon|29
    America/Nome|26
    America/North_Dakota/Beulah|15
    America/North_Dakota/Center|15
    America/North_Dakota/New_Salem|15
    America/Ojinaga|6
    America/Pangnirtung|31
    America/Porto_Velho|68
    America/Punta_Arenas|88
    America/Rainy_River|35
    America/Rankin_Inlet|35
    America/Resolute|35
    America/Rio_Branco|78
    America/Santa_Isabel|45
    America/Santarem|62
    America/Scoresbysund|40
    America/Shiprock|4
    America/Sitka|26
    America/St_Barthelemy|49
    America/St_Kitts|49
    America/St_Lucia|58
    America/St_Thomas|49
    America/St_Vincent|58
    America/Swift_Current|36
    America/Thule|37
    America/Thunder_Bay|29
    America/Tortola|49
    America/Whitehorse|16
    America/Yakutat|26
    America/Yellowknife|33
    Antarctica/Casey|286
    Antarctica/Davis|252
    Antarctica/DumontDUrville|285
    Antarctica/Macquarie|289
    Antarctica/Mawson|233
    Antarctica/McMurdo|295
    Antarctica/Palmer|88
    Antarctica/Rothera|88
    Antarctica/South_Pole|293
    Antarctica/Syowa|214
    Antarctica/Vostok|233
    Arctic/Longyearbyen|132
    Asia/Aden|201
    Asia/Anadyr|316
    Asia/Aqtau|236
    Asia/Aqtobe|236
    Asia/Atyrau|236
    Asia/Barnaul|241
    Asia/Calcutta|217
    Asia/Chita|282
    Asia/Choibalsan|275
    Asia/Chongqing|267
    Asia/Damascus|176
    Asia/Famagusta|152
    Asia/Gaza|168
    Asia/Harbin|267
    Asia/Hebron|169
    Asia/Hovd|241
    Asia/Kamchatka|316
    Asia/Kashgar|274
    Asia/Katmandu|226
    Asia/Khandyga|278
    Asia/Krasnoyarsk|241
    Asia/Kuching|258
    Asia/Magadan|317
    Asia/Novokuznetsk|241
    Asia/Omsk|237
    Asia/Oral|236
    Asia/Pontianak|252
    Asia/Qostanay|236
    Asia/Qyzylorda|236
    Asia/Rangoon|244
    Asia/Sakhalin|317
    Asia/Samarkand|234
    Asia/Srednekolymsk|317
    Asia/Tel_Aviv|168
    Asia/Tomsk|241
    Asia/Ust-Nera|243
    Asia/Yakutsk|278
    Atlantic/Bermuda|37
    Atlantic/Faroe|94
    Atlantic/Madeira|97
    Atlantic/South_Georgia|69
    Atlantic/St_Helena|195
    Australia/Broken_Hill|287
    Australia/Currie|289
    Australia/Lindeman|285
    Etc/GMT|96
    Etc/GMT+0|96
    Etc/GMT+1|196
    Etc/GMT+10|27
    Etc/GMT+11|308
    Etc/GMT+12|308
    Etc/GMT+2|69
    Etc/GMT+3|70
    Etc/GMT+4|81
    Etc/GMT+5|78
    Etc/GMT+6|52
    Etc/GMT+7|16
    Etc/GMT+8|312
    Etc/GMT+9|310
    Etc/GMT-0|96
    Etc/GMT-1|192
    Etc/GMT-10|298
    Etc/GMT-11|300
    Etc/GMT-12|306
    Etc/GMT-13|304
    Etc/GMT-14|307
    Etc/GMT-2|206
    Etc/GMT-3|162
    Etc/GMT-4|166
    Etc/GMT-5|229
    Etc/GMT-6|227
    Etc/GMT-7|246
    Etc/GMT-8|257
    Etc/GMT-9|276
    Etc/GMT0|96
    Etc/Greenwich|96
    Etc/UTC|96
    Etc/Universal|96
    Etc/Zulu|96
    Europe/Andorra|105
    Europe/Astrakhan|161
    Europe/Busingen|121
    Europe/Gibraltar|107
    Europe/Guernsey|90
    Europe/Isle_of_Man|95
    Europe/Jersey|90
    Europe/Kiev|154
    Europe/Kirov|158
    Europe/Mariehamn|136
    Europe/Monaco|103
    Europe/Podgorica|147
    Europe/San_Marino|122
    Europe/Saratov|161
    Europe/Simferopol|164
    Europe/Ulyanovsk|161
    Europe/Uzhgorod|154
    Europe/Vaduz|113
    Europe/Vatican|122
    Europe/Volgograd|158
    Europe/Zaporozhye|154
    GMT|96
    Indian/Chagos|227
    Indian/Christmas|252
    Indian/Comoro|203
    Indian/Kerguelen|233
    Indian/Mayotte|214
    Indian/Reunion|215
    Pacific/Bougainville|301
    Pacific/Chuuk|299
    Pacific/Enderbury|304
    Pacific/Fakaofo|304
    Pacific/Galapagos|56
    Pacific/Johnston|27
    Pacific/Kanton|304
    Pacific/Kosrae|317
    Pacific/Kwajalein|316
    Pacific/Midway|308
    Pacific/Nauru|306
    Pacific/Ponape|317
    Pacific/Saipan|299
    Pacific/Truk|299
    Pacific/Wake|316
    Pacific/Wallis|315
    UTC|96
    """
}
