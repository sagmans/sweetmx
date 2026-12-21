#!/usr/bin/env -S uv run --no-project --python-preference only-managed python
# Offline map-data and city-catalog generator for WorldClockMapData.swift and
# WorldClockCityCatalog.swift from Public Domain Natural Earth 110m land polygons
# and macOS /usr/share/zoneinfo/zone.tab timezone metadata.
#
# Usage:
#   scripts/generate-world-clock-data.py --fetch
#   scripts/generate-world-clock-data.py --land-geojson <path> [--zone-tab <path>]
#
# Environment: uses Python >= 3.11 stdlib only; --fetch downloads pinned Natural Earth
# v5.1.2 over HTTPS with timeout=30 and strict SHA-256 verification before writing.
# Exit: 0 when files generate cleanly; 1 on validation/network/IO errors; 2 on CLI errors.

from __future__ import annotations

import argparse
import base64
import datetime
import hashlib
import json
import math
import os
import re
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request
import zoneinfo
from dataclasses import dataclass
from pathlib import Path

NATURAL_EARTH_URL = (
    "https://raw.githubusercontent.com/nvkelso/natural-earth-vector/"
    "v5.1.2/geojson/ne_110m_land.geojson"
)
NATURAL_EARTH_SHA256 = (
    "9e0729ee253ca7d7a5c4ae9395fb1902264c5377c52e224d13dd85010e2835d9"
)
FETCH_TIMEOUT_SECONDS = 30
MAX_GEOJSON_BYTES = 8 * 1024 * 1024
COORD_SCALE = 100
BASE64_WRAP_COLS = 100
DEFAULT_ZONE_TAB = Path("/usr/share/zoneinfo/zone.tab")
SLUG_RE = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
ISO6709_RE = re.compile(r"^([+-])(\d{2})(\d{2})(\d{2})?([+-])(\d{3})(\d{2})(\d{2})?$")
MAX_SLUG_LENGTH = 64

# Explicit links for legacy macOS TimeZone identifiers missing from zone.tab and UTC/GMT/Etc zones.
LEGACY_TIMEZONE_LINKS: dict[str, str] = {
    "America/Godthab": "America/Nuuk",
    "America/Montreal": "America/Toronto",
    "America/Nipigon": "America/Toronto",
    "America/Pangnirtung": "America/Iqaluit",
    "America/Rainy_River": "America/Winnipeg",
    "America/Santa_Isabel": "America/Tijuana",
    "America/Shiprock": "America/Denver",
    "America/Thunder_Bay": "America/Toronto",
    "America/Yellowknife": "America/Edmonton",
    "Antarctica/South_Pole": "Pacific/Auckland",
    "Asia/Calcutta": "Asia/Kolkata",
    "Asia/Choibalsan": "Asia/Ulaanbaatar",
    "Asia/Chongqing": "Asia/Shanghai",
    "Asia/Harbin": "Asia/Shanghai",
    "Asia/Kashgar": "Asia/Urumqi",
    "Asia/Katmandu": "Asia/Kathmandu",
    "Asia/Rangoon": "Asia/Yangon",
    "Asia/Tel_Aviv": "Asia/Jerusalem",
    "Australia/Currie": "Australia/Hobart",
    "Europe/Kiev": "Europe/Kyiv",
    "Europe/Uzhgorod": "Europe/Kyiv",
    "Europe/Zaporozhye": "Europe/Kyiv",
    "Pacific/Enderbury": "Pacific/Kanton",
    "Pacific/Johnston": "Pacific/Honolulu",
    "Pacific/Ponape": "Pacific/Pohnpei",
    "Pacific/Truk": "Pacific/Chuuk",
    "GMT": "Atlantic/Reykjavik",
    "UTC": "Atlantic/Reykjavik",
    "Etc/UTC": "Atlantic/Reykjavik",
    "Etc/GMT": "Atlantic/Reykjavik",
    "Etc/GMT+0": "Atlantic/Reykjavik",
    "Etc/GMT-0": "Atlantic/Reykjavik",
    "Etc/GMT0": "Atlantic/Reykjavik",
    "Etc/Greenwich": "Atlantic/Reykjavik",
    "Etc/Universal": "Atlantic/Reykjavik",
    "Etc/Zulu": "Atlantic/Reykjavik",
    "Etc/GMT+12": "Pacific/Pago_Pago",
    "Etc/GMT+11": "Pacific/Pago_Pago",
    "Etc/GMT+10": "Pacific/Honolulu",
    "Etc/GMT+9": "America/Anchorage",
    "Etc/GMT+8": "Pacific/Pitcairn",
    "Etc/GMT+7": "America/Phoenix",
    "Etc/GMT+6": "America/Guatemala",
    "Etc/GMT+5": "America/Lima",
    "Etc/GMT+4": "America/Caracas",
    "Etc/GMT+3": "America/Argentina/Buenos_Aires",
    "Etc/GMT+2": "America/Noronha",
    "Etc/GMT+1": "Atlantic/Cape_Verde",
    "Etc/GMT-1": "Africa/Lagos",
    "Etc/GMT-2": "Africa/Johannesburg",
    "Etc/GMT-3": "Europe/Istanbul",
    "Etc/GMT-4": "Asia/Dubai",
    "Etc/GMT-5": "Asia/Karachi",
    "Etc/GMT-6": "Asia/Dhaka",
    "Etc/GMT-7": "Asia/Bangkok",
    "Etc/GMT-8": "Asia/Singapore",
    "Etc/GMT-9": "Asia/Tokyo",
    "Etc/GMT-10": "Pacific/Port_Moresby",
    "Etc/GMT-11": "Pacific/Noumea",
    "Etc/GMT-12": "Pacific/Tarawa",
    "Etc/GMT-13": "Pacific/Apia",
    "Etc/GMT-14": "Pacific/Kiritimati",
}

# Pipe-delimited source table: id|name|country|countryCode|ianaIdentifier|lat|lon|aliases
# First city sharing an ianaIdentifier acts as that zone's canonical resolveHomeCity target.
CURATED_CITY_TABLE = """
new-york|New York|United States|US|America/New_York|40.71|-74.01|NYC,Manhattan,EST,EDT,ET
san-francisco|San Francisco|United States|US|America/Los_Angeles|37.77|-122.42|SF,Bay Area,PST,PDT,PT
los-angeles|Los Angeles|United States|US|America/Los_Angeles|34.05|-118.24|LA,Hollywood,PST,PDT,PT
chicago|Chicago|United States|US|America/Chicago|41.88|-87.63|CHI,CST,CDT,CT
denver|Denver|United States|US|America/Denver|39.74|-104.99|DEN,MST,MDT,MT
seattle|Seattle|United States|US|America/Los_Angeles|47.61|-122.33|SEA,PST,PDT
austin|Austin|United States|US|America/Chicago|30.27|-97.74|AUS,Texas,CST,CDT
boston|Boston|United States|US|America/New_York|42.36|-71.06|BOS,EST,EDT
washington|Washington|United States|US|America/New_York|38.91|-77.04|DC,Washington DC,EST,EDT
miami|Miami|United States|US|America/New_York|25.76|-80.19|MIA,EST,EDT
atlanta|Atlanta|United States|US|America/New_York|33.75|-84.39|ATL,EST,EDT
philadelphia|Philadelphia|United States|US|America/New_York|39.95|-75.17|PHL,Philly,EST,EDT
detroit|Detroit|United States|US|America/Detroit|42.33|-83.05|DTW,EST,EDT
dallas|Dallas|United States|US|America/Chicago|32.78|-96.80|DFW,CST,CDT
houston|Houston|United States|US|America/Chicago|29.76|-95.37|IAH,CST,CDT
minneapolis|Minneapolis|United States|US|America/Chicago|44.98|-93.27|MSP,CST,CDT
phoenix|Phoenix|United States|US|America/Phoenix|33.45|-112.07|PHX,Arizona,MST
las-vegas|Las Vegas|United States|US|America/Los_Angeles|36.17|-115.14|LAS,Vegas,PST,PDT
san-diego|San Diego|United States|US|America/Los_Angeles|32.72|-117.16|SAN,PST,PDT
portland|Portland|United States|US|America/Los_Angeles|45.52|-122.68|PDX,Oregon,PST,PDT
salt-lake-city|Salt Lake City|United States|US|America/Denver|40.76|-111.89|SLC,Utah,MST,MDT
nashville|Nashville|United States|US|America/Chicago|36.16|-86.78|BNA
new-orleans|New Orleans|United States|US|America/Chicago|29.95|-90.07|MSY
charlotte|Charlotte|United States|US|America/New_York|35.23|-80.84|CLT
indianapolis|Indianapolis|United States|US|America/Indiana/Indianapolis|39.77|-86.16|IND
boise|Boise|United States|US|America/Boise|43.62|-116.21|BOI
anchorage|Anchorage|United States|US|America/Anchorage|61.22|-149.90|ANC,Alaska,AKST,AKDT
honolulu|Honolulu|United States|US|Pacific/Honolulu|21.31|-157.86|HNL,Hawaii,HST
toronto|Toronto|Canada|CA|America/Toronto|43.65|-79.38|YYZ,Ontario,EST,EDT
vancouver|Vancouver|Canada|CA|America/Vancouver|49.28|-123.12|YVR,PST,PDT
montreal|Montreal|Canada|CA|America/Toronto|45.50|-73.57|YUL,Montréal,Quebec
ottawa|Ottawa|Canada|CA|America/Toronto|45.42|-75.70|YOW,Canada
calgary|Calgary|Canada|CA|America/Edmonton|51.04|-114.07|YYC,Alberta,MST,MDT
edmonton|Edmonton|Canada|CA|America/Edmonton|53.54|-113.49|YEG,Alberta
winnipeg|Winnipeg|Canada|CA|America/Winnipeg|49.90|-97.14|YWG,Manitoba,CST,CDT
regina|Regina|Canada|CA|America/Regina|50.45|-104.62|YQR,Saskatchewan
halifax|Halifax|Canada|CA|America/Halifax|44.65|-63.57|YHZ,Nova Scotia,AST,ADT
st-johns|St. John's|Canada|CA|America/St_Johns|47.56|-52.71|YYT,Newfoundland,NST,NDT
nuuk|Nuuk|Greenland|GL|America/Nuuk|64.18|-51.72|GOH,Godthab,Kalaallit Nunaat
mexico-city|Mexico City|Mexico|MX|America/Mexico_City|19.43|-99.13|CDMX,MEX,Ciudad de Mexico
guadalajara|Guadalajara|Mexico|MX|America/Mexico_City|20.66|-103.35|GDL,Jalisco
monterrey|Monterrey|Mexico|MX|America/Monterrey|25.69|-100.32|MTY,Nuevo Leon
cancun|Cancun|Mexico|MX|America/Cancun|21.16|-86.85|CUN,Cancún
tijuana|Tijuana|Mexico|MX|America/Tijuana|32.51|-117.04|TIJ,Baja California
havana|Havana|Cuba|CU|America/Havana|23.11|-82.37|HAV,La Habana
nassau|Nassau|Bahamas|BS|America/Nassau|25.04|-77.35|NAS
kingston|Kingston|Jamaica|JM|America/Jamaica|18.00|-76.79|KIN
san-juan|San Juan|Puerto Rico|PR|America/Puerto_Rico|18.47|-66.11|SJU
santo-domingo|Santo Domingo|Dominican Republic|DO|America/Santo_Domingo|18.49|-69.93|SDQ
port-au-prince|Port-au-Prince|Haiti|HT|America/Port-au-Prince|18.54|-72.34|PAP
guatemala-city|Guatemala City|Guatemala|GT|America/Guatemala|14.63|-90.51|GUA
san-salvador|San Salvador|El Salvador|SV|America/El_Salvador|13.69|-89.22|SAL
tegucigalpa|Tegucigalpa|Honduras|HN|America/Tegucigalpa|14.07|-87.19|TGU
managua|Managua|Nicaragua|NI|America/Managua|12.11|-86.24|MGA
san-jose|San José|Costa Rica|CR|America/Costa_Rica|9.93|-84.09|SJO,San Jose
panama-city|Panama City|Panama|PA|America/Panama|8.98|-79.52|PTY,Ciudad de Panama
bridgetown|Bridgetown|Barbados|BB|America/Barbados|13.10|-59.62|BGI
port-of-spain|Port of Spain|Trinidad and Tobago|TT|America/Port_of_Spain|10.66|-61.51|POS
sao-paulo|São Paulo|Brazil|BR|America/Sao_Paulo|-23.55|-46.63|GRU,Sao Paulo,BRT
rio-de-janeiro|Rio de Janeiro|Brazil|BR|America/Sao_Paulo|-22.91|-43.17|GIG,Rio
brasilia|Brasília|Brazil|BR|America/Sao_Paulo|-15.79|-47.88|BSB,Brasilia
belo-horizonte|Belo Horizonte|Brazil|BR|America/Sao_Paulo|-19.92|-43.94|CNF
porto-alegre|Porto Alegre|Brazil|BR|America/Sao_Paulo|-30.03|-51.22|POA
salvador|Salvador|Brazil|BR|America/Bahia|-12.97|-38.50|SSA,Bahia
recife|Recife|Brazil|BR|America/Recife|-8.05|-34.88|REC
fortaleza|Fortaleza|Brazil|BR|America/Fortaleza|-3.73|-38.53|FOR,Ceara
manaus|Manaus|Brazil|BR|America/Manaus|-3.12|-60.02|MAO,Amazonas
fernando-de-noronha|Fernando de Noronha|Brazil|BR|America/Noronha|-3.85|-32.42|FEN,Noronha
buenos-aires|Buenos Aires|Argentina|AR|America/Argentina/Buenos_Aires|-34.60|-58.38|EZE,ART
cordoba|Córdoba|Argentina|AR|America/Argentina/Cordoba|-31.42|-64.19|COR,Cordoba
mendoza|Mendoza|Argentina|AR|America/Argentina/Mendoza|-32.89|-68.85|MDZ
santiago|Santiago|Chile|CL|America/Santiago|-33.45|-70.67|SCL,CLT
bogota|Bogotá|Colombia|CO|America/Bogota|4.71|-74.07|BOG,Bogota,COT
medellin|Medellín|Colombia|CO|America/Bogota|6.24|-75.58|MDE,Medellin
cali|Cali|Colombia|CO|America/Bogota|3.45|-76.53|CLO
lima|Lima|Peru|PE|America/Lima|-12.05|-77.04|LIM,PET
quito|Quito|Ecuador|EC|America/Guayaquil|-0.18|-78.47|UIO,Ecuador
guayaquil|Guayaquil|Ecuador|EC|America/Guayaquil|-2.19|-79.89|GYE
caracas|Caracas|Venezuela|VE|America/Caracas|10.48|-66.90|CCS,VET
la-paz|La Paz|Bolivia|BO|America/La_Paz|-16.50|-68.15|LPB,BOT
asuncion|Asunción|Paraguay|PY|America/Asuncion|-25.26|-57.58|ASU,Asuncion
montevideo|Montevideo|Uruguay|UY|America/Montevideo|-34.90|-56.16|MVD,UYT
georgetown|Georgetown|Guyana|GY|America/Guyana|6.80|-58.16|GEO
paramaribo|Paramaribo|Suriname|SR|America/Paramaribo|5.85|-55.20|PBM
cayenne|Cayenne|French Guiana|GF|America/Cayenne|4.92|-52.31|CAY
stanley|Stanley|Falkland Islands|FK|Atlantic/Stanley|-51.70|-57.85|MPN
london|London|United Kingdom|GB|Europe/London|51.51|-0.13|LHR,UK,Britain,England,UTC,GMT,BST
edinburgh|Edinburgh|United Kingdom|GB|Europe/London|55.95|-3.19|EDI,Scotland,UK
manchester|Manchester|United Kingdom|GB|Europe/London|53.48|-2.24|MAN,UK
birmingham|Birmingham|United Kingdom|GB|Europe/London|52.49|-1.90|BHX,UK
glasgow|Glasgow|United Kingdom|GB|Europe/London|55.86|-4.25|GLA,Scotland
dublin|Dublin|Ireland|IE|Europe/Dublin|53.35|-6.26|DUB,IST,Ireland
reykjavik|Reykjavik|Iceland|IS|Atlantic/Reykjavik|64.15|-21.94|KEF,Reykjavík,UTC,GMT
lisbon|Lisbon|Portugal|PT|Europe/Lisbon|38.72|-9.14|LIS,Lisboa,WET,WEST
porto|Porto|Portugal|PT|Europe/Lisbon|41.16|-8.63|OPO,Oporto
ponta-delgada|Ponta Delgada|Portugal|PT|Atlantic/Azores|37.74|-25.67|PDL,Azores,AZOT
paris|Paris|France|FR|Europe/Paris|48.86|2.35|CDG,CET,CEST
lyon|Lyon|France|FR|Europe/Paris|45.76|4.84|LYS
marseille|Marseille|France|FR|Europe/Paris|43.30|5.37|MRS
nice|Nice|France|FR|Europe/Paris|43.71|7.26|NCE
madrid|Madrid|Spain|ES|Europe/Madrid|40.42|-3.70|MAD,CET,CEST
barcelona|Barcelona|Spain|ES|Europe/Madrid|41.39|2.17|BCN,Catalonia
valencia|Valencia|Spain|ES|Europe/Madrid|39.47|-0.38|VLC
seville|Seville|Spain|ES|Europe/Madrid|37.39|-5.98|SVQ,Sevilla
las-palmas|Las Palmas|Spain|ES|Atlantic/Canary|28.12|-15.43|LPA,Canary Islands
amsterdam|Amsterdam|Netherlands|NL|Europe/Amsterdam|52.37|4.90|AMS,Holland,CET,CEST
rotterdam|Rotterdam|Netherlands|NL|Europe/Amsterdam|51.92|4.48|RTM
brussels|Brussels|Belgium|BE|Europe/Brussels|50.85|4.35|BRU,Bruxelles,CET
luxembourg|Luxembourg|Luxembourg|LU|Europe/Luxembourg|49.61|6.13|LUX
zurich|Zurich|Switzerland|CH|Europe/Zurich|47.37|8.54|ZRH,Zürich,CET,CEST
geneva|Geneva|Switzerland|CH|Europe/Zurich|46.20|6.14|GVA,Genève
basel|Basel|Switzerland|CH|Europe/Zurich|47.56|7.59|BSL,Bâle
berlin|Berlin|Germany|DE|Europe/Berlin|52.52|13.40|BER,CET,CEST
munich|Munich|Germany|DE|Europe/Berlin|48.14|11.58|MUC,München
frankfurt|Frankfurt|Germany|DE|Europe/Berlin|50.11|8.68|FRA
hamburg|Hamburg|Germany|DE|Europe/Berlin|53.55|9.99|HAM
cologne|Cologne|Germany|DE|Europe/Berlin|50.94|6.96|CGN,Köln
stuttgart|Stuttgart|Germany|DE|Europe/Berlin|48.78|9.18|STR
rome|Rome|Italy|IT|Europe/Rome|41.90|12.50|FCO,Roma,CET,CEST
milan|Milan|Italy|IT|Europe/Rome|45.46|9.19|MXP,Milano
naples|Naples|Italy|IT|Europe/Rome|40.85|14.27|NAP,Napoli
vienna|Vienna|Austria|AT|Europe/Vienna|48.21|16.37|VIE,Wien,CET
prague|Prague|Czechia|CZ|Europe/Prague|50.08|14.44|PRG,Praha,Czech Republic
warsaw|Warsaw|Poland|PL|Europe/Warsaw|52.23|21.01|WAW,Warszawa,CET
krakow|Kraków|Poland|PL|Europe/Warsaw|50.06|19.94|KRK,Krakow
gdansk|Gdańsk|Poland|PL|Europe/Warsaw|54.35|18.65|GDN,Gdansk
copenhagen|Copenhagen|Denmark|DK|Europe/Copenhagen|55.68|12.57|CPH,Kobenhavn
oslo|Oslo|Norway|NO|Europe/Oslo|59.91|10.75|OSL,CET
bergen|Bergen|Norway|NO|Europe/Oslo|60.39|5.32|BGO
stockholm|Stockholm|Sweden|SE|Europe/Stockholm|59.33|18.07|ARN,CET
gothenburg|Gothenburg|Sweden|SE|Europe/Stockholm|57.71|11.97|GOT,Göteborg
malmo|Malmö|Sweden|SE|Europe/Stockholm|55.61|13.00|MMX,Malmo
helsinki|Helsinki|Finland|FI|Europe/Helsinki|60.17|24.94|HEL,EET,EEST
tallinn|Tallinn|Estonia|EE|Europe/Tallinn|59.44|24.75|TLL,EET
riga|Riga|Latvia|LV|Europe/Riga|56.95|24.11|RIX,EET
vilnius|Vilnius|Lithuania|LT|Europe/Vilnius|54.69|25.28|VNO,EET
budapest|Budapest|Hungary|HU|Europe/Budapest|47.50|19.04|BUD,CET
bratislava|Bratislava|Slovakia|SK|Europe/Bratislava|48.15|17.11|BTS
ljubljana|Ljubljana|Slovenia|SI|Europe/Ljubljana|46.06|14.51|LJU
zagreb|Zagreb|Croatia|HR|Europe/Zagreb|45.81|15.98|ZAG
belgrade|Belgrade|Serbia|RS|Europe/Belgrade|44.79|20.45|BEG,Beograd
sarajevo|Sarajevo|Bosnia and Herzegovina|BA|Europe/Sarajevo|43.86|18.41|SJJ
skopje|Skopje|North Macedonia|MK|Europe/Skopje|42.00|21.43|SKP
tirana|Tirana|Albania|AL|Europe/Tirane|41.33|19.82|TIA
bucharest|Bucharest|Romania|RO|Europe/Bucharest|44.43|26.10|OTP,Bucuresti,EET
sofia|Sofia|Bulgaria|BG|Europe/Sofia|42.70|23.32|SOF,EET
athens|Athens|Greece|GR|Europe/Athens|37.98|23.73|ATH,EET,EEST
thessaloniki|Thessaloniki|Greece|GR|Europe/Athens|40.64|22.94|SKG
nicosia|Nicosia|Cyprus|CY|Asia/Nicosia|35.19|33.38|ECN,LCA
valletta|Valletta|Malta|MT|Europe/Malta|35.90|14.51|MLA
kyiv|Kyiv|Ukraine|UA|Europe/Kyiv|50.45|30.52|KBP,Kiev,EET
lviv|Lviv|Ukraine|UA|Europe/Kyiv|49.84|24.03|LWO
chisinau|Chișinău|Moldova|MD|Europe/Chisinau|47.01|28.86|KIV,Chisinau
minsk|Minsk|Belarus|BY|Europe/Minsk|53.90|27.57|MSQ
moscow|Moscow|Russia|RU|Europe/Moscow|55.76|37.62|SVO,MSK,Moskva
st-petersburg|St. Petersburg|Russia|RU|Europe/Moscow|59.93|30.34|LED,Saint Petersburg
kaliningrad|Kaliningrad|Russia|RU|Europe/Kaliningrad|54.71|20.45|KGD
samara|Samara|Russia|RU|Europe/Samara|53.20|50.15|KUF
istanbul|Istanbul|Turkey|TR|Europe/Istanbul|41.01|28.98|IST,SAW,İstanbul,Turkiye,Türkiye,TRT,Constantinople
bursa|Bursa|Turkey|TR|Europe/Istanbul|40.19|29.06|YEI,Turkiye,Türkiye,TRT
ankara|Ankara|Turkey|TR|Europe/Istanbul|39.93|32.86|ESB,Turkiye,Türkiye,TRT
izmir|Izmir|Turkey|TR|Europe/Istanbul|38.42|27.14|ADB,İzmir,Turkiye,Türkiye,TRT
dubai|Dubai|United Arab Emirates|AE|Asia/Dubai|25.20|55.27|DXB,UAE,GST
abu-dhabi|Abu Dhabi|United Arab Emirates|AE|Asia/Dubai|24.45|54.38|AUH,UAE
tel-aviv|Tel Aviv|Israel|IL|Asia/Jerusalem|32.09|34.78|TLV,Israel,IST,IDT
jerusalem|Jerusalem|Israel|IL|Asia/Jerusalem|31.77|35.21|Israel
riyadh|Riyadh|Saudi Arabia|SA|Asia/Riyadh|24.71|46.68|RUH,KSA
jeddah|Jeddah|Saudi Arabia|SA|Asia/Riyadh|21.49|39.19|JED
doha|Doha|Qatar|QA|Asia/Qatar|25.29|51.53|DOH
kuwait-city|Kuwait City|Kuwait|KW|Asia/Kuwait|29.38|47.98|KWI
manama|Manama|Bahrain|BH|Asia/Bahrain|26.23|50.59|BAH
muscat|Muscat|Oman|OM|Asia/Muscat|23.59|58.38|MCT
amman|Amman|Jordan|JO|Asia/Amman|31.95|35.93|AMM
beirut|Beirut|Lebanon|LB|Asia/Beirut|33.89|35.50|BEY
baghdad|Baghdad|Iraq|IQ|Asia/Baghdad|33.31|44.37|BGW
tehran|Tehran|Iran|IR|Asia/Tehran|35.69|51.39|IKA,THR,IRST
baku|Baku|Azerbaijan|AZ|Asia/Baku|40.41|49.87|GYD,AZT
tbilisi|Tbilisi|Georgia|GE|Asia/Tbilisi|41.72|44.83|TBS,GET
yerevan|Yerevan|Armenia|AM|Asia/Yerevan|40.18|44.51|EVN,AMT
cairo|Cairo|Egypt|EG|Africa/Cairo|30.04|31.24|CAI,EET
alexandria|Alexandria|Egypt|EG|Africa/Cairo|31.20|29.92|HBE
casablanca|Casablanca|Morocco|MA|Africa/Casablanca|33.57|-7.59|CMN,WET
rabat|Rabat|Morocco|MA|Africa/Casablanca|34.02|-6.84|RBA
marrakesh|Marrakesh|Morocco|MA|Africa/Casablanca|31.63|-7.98|RAK,Marrakech
algiers|Algiers|Algeria|DZ|Africa/Algiers|36.75|3.06|ALG,CET
tunis|Tunis|Tunisia|TN|Africa/Tunis|36.81|10.18|TUN,CET
tripoli|Tripoli|Libya|LY|Africa/Tripoli|32.89|13.19|TIP
accra|Accra|Ghana|GH|Africa/Accra|5.60|-0.19|ACC,Ghana,UTC,GMT
lagos|Lagos|Nigeria|NG|Africa/Lagos|6.52|3.38|LOS,WAT
abuja|Abuja|Nigeria|NG|Africa/Lagos|9.08|7.40|ABV
dakar|Dakar|Senegal|SN|Africa/Dakar|14.72|-17.47|DSS,GMT
abidjan|Abidjan|Côte d'Ivoire|CI|Africa/Abidjan|5.36|-4.01|ABJ,Ivory Coast
praia|Praia|Cabo Verde|CV|Atlantic/Cape_Verde|14.93|-23.51|RAI,Cape Verde,CVT
kinshasa|Kinshasa|DR Congo|CD|Africa/Kinshasa|-4.44|15.27|FIH
luanda|Luanda|Angola|AO|Africa/Luanda|-8.84|13.23|LAD
douala|Douala|Cameroon|CM|Africa/Douala|4.05|9.77|DLA
nairobi|Nairobi|Kenya|KE|Africa/Nairobi|-1.29|36.82|NBO,EAT
addis-ababa|Addis Ababa|Ethiopia|ET|Africa/Addis_Ababa|9.03|38.74|ADD,EAT
kampala|Kampala|Uganda|UG|Africa/Kampala|0.35|32.58|EBB
dar-es-salaam|Dar es Salaam|Tanzania|TZ|Africa/Dar_es_Salaam|-6.79|39.21|DAR
kigali|Kigali|Rwanda|RW|Africa/Kigali|-1.94|30.06|KGL
khartoum|Khartoum|Sudan|SD|Africa/Khartoum|15.50|32.56|KRT
johannesburg|Johannesburg|South Africa|ZA|Africa/Johannesburg|-26.20|28.05|JNB,SAST
cape-town|Cape Town|South Africa|ZA|Africa/Johannesburg|-33.92|18.42|CPT,SAST
durban|Durban|South Africa|ZA|Africa/Johannesburg|-29.86|31.02|DUR
harare|Harare|Zimbabwe|ZW|Africa/Harare|-17.83|31.05|HRE
lusaka|Lusaka|Zambia|ZM|Africa/Lusaka|-15.39|28.32|LUN
maputo|Maputo|Mozambique|MZ|Africa/Maputo|-25.97|32.57|MPM
windhoek|Windhoek|Namibia|NA|Africa/Windhoek|-22.56|17.07|WDH
gaborone|Gaborone|Botswana|BW|Africa/Gaborone|-24.63|25.92|GBE
antananarivo|Antananarivo|Madagascar|MG|Indian/Antananarivo|-18.88|47.51|TNR
port-louis|Port Louis|Mauritius|MU|Indian/Mauritius|-20.16|57.50|MRU,MUT
victoria-seychelles|Victoria|Seychelles|SC|Indian/Mahe|-4.62|55.45|SEZ,Mahe
mumbai|Mumbai|India|IN|Asia/Kolkata|19.08|72.88|BOM,Bombay,IST
bengaluru|Bengaluru|India|IN|Asia/Kolkata|12.97|77.59|BLR,Bangalore,IST
new-delhi|New Delhi|India|IN|Asia/Kolkata|28.61|77.21|DEL,Delhi,IST
chennai|Chennai|India|IN|Asia/Kolkata|13.08|80.27|MAA,Madras,IST
hyderabad|Hyderabad|India|IN|Asia/Kolkata|17.39|78.49|HYD,IST
kolkata|Kolkata|India|IN|Asia/Kolkata|22.57|88.36|CCU,Calcutta,IST
pune|Pune|India|IN|Asia/Kolkata|18.52|73.86|PNQ,IST
ahmedabad|Ahmedabad|India|IN|Asia/Kolkata|23.02|72.57|AMD,IST
colombo|Colombo|Sri Lanka|LK|Asia/Colombo|6.93|79.86|CMB
kathmandu|Kathmandu|Nepal|NP|Asia/Kathmandu|27.72|85.32|KTM,Katmandu,NPT
dhaka|Dhaka|Bangladesh|BD|Asia/Dhaka|23.81|90.41|DAC,BST
thimphu|Thimphu|Bhutan|BT|Asia/Thimphu|27.47|89.64|PBH
karachi|Karachi|Pakistan|PK|Asia/Karachi|24.86|67.00|KHI,PKT
lahore|Lahore|Pakistan|PK|Asia/Karachi|31.52|74.36|LHE,PKT
islamabad|Islamabad|Pakistan|PK|Asia/Karachi|33.68|73.05|ISB,PKT
kabul|Kabul|Afghanistan|AF|Asia/Kabul|34.56|69.21|KBL,AFT
male|Malé|Maldives|MV|Indian/Maldives|4.18|73.51|MLE,Male
tashkent|Tashkent|Uzbekistan|UZ|Asia/Tashkent|41.30|69.24|TAS
almaty|Almaty|Kazakhstan|KZ|Asia/Almaty|43.22|76.85|ALA
astana|Astana|Kazakhstan|KZ|Asia/Almaty|51.16|71.47|NQZ,Nur-Sultan
bishkek|Bishkek|Kyrgyzstan|KG|Asia/Bishkek|42.87|74.57|FRU
dushanbe|Dushanbe|Tajikistan|TJ|Asia/Dushanbe|38.56|68.79|DYU
ashgabat|Ashgabat|Turkmenistan|TM|Asia/Ashgabat|37.96|58.33|ASB
yekaterinburg|Yekaterinburg|Russia|RU|Asia/Yekaterinburg|56.84|60.60|SVX
novosibirsk|Novosibirsk|Russia|RU|Asia/Novosibirsk|55.01|82.93|OVB
irkutsk|Irkutsk|Russia|RU|Asia/Irkutsk|52.29|104.30|IKT
vladivostok|Vladivostok|Russia|RU|Asia/Vladivostok|43.12|131.89|VVO
yangon|Yangon|Myanmar|MM|Asia/Yangon|16.84|96.17|RGN,Rangoon,MMT
cocos-islands|West Island|Cocos Islands|CC|Indian/Cocos|-12.19|96.83|CCK,Cocos
bangkok|Bangkok|Thailand|TH|Asia/Bangkok|13.76|100.50|BKK,ICT
phuket|Phuket|Thailand|TH|Asia/Bangkok|7.88|98.39|HKT
ho-chi-minh-city|Ho Chi Minh City|Vietnam|VN|Asia/Ho_Chi_Minh|10.82|106.63|SGN,Saigon
hanoi|Hanoi|Vietnam|VN|Asia/Bangkok|21.03|105.83|HAN
phnom-penh|Phnom Penh|Cambodia|KH|Asia/Phnom_Penh|11.56|104.92|PNH
vientiane|Vientiane|Laos|LA|Asia/Vientiane|17.97|102.63|VTE
jakarta|Jakarta|Indonesia|ID|Asia/Jakarta|-6.21|106.85|CGK,WIB
surabaya|Surabaya|Indonesia|ID|Asia/Jakarta|-7.25|112.75|SUB
bali|Denpasar|Indonesia|ID|Asia/Makassar|-8.67|115.21|DPS,Bali,WITA
makassar|Makassar|Indonesia|ID|Asia/Makassar|-5.15|119.43|UPG,WITA
jayapura|Jayapura|Indonesia|ID|Asia/Jayapura|-2.59|140.67|DJJ,WIT
singapore|Singapore|Singapore|SG|Asia/Singapore|1.35|103.82|SIN,SGT
kuala-lumpur|Kuala Lumpur|Malaysia|MY|Asia/Kuala_Lumpur|3.14|101.69|KUL,KL,MYT
bandar-seri-begawan|Bandar Seri Begawan|Brunei|BN|Asia/Brunei|4.90|114.94|BWN
manila|Manila|Philippines|PH|Asia/Manila|14.60|120.98|MNL,PHT
cebu|Cebu City|Philippines|PH|Asia/Manila|10.32|123.89|CEB
dili|Dili|Timor-Leste|TL|Asia/Dili|-8.56|125.57|DIL
hong-kong|Hong Kong|Hong Kong|HK|Asia/Hong_Kong|22.32|114.17|HKG,HKT
macau|Macau|Macao|MO|Asia/Macau|22.20|113.54|MFM
taipei|Taipei|Taiwan|TW|Asia/Taipei|25.03|121.57|TPE,CST
kaohsiung|Kaohsiung|Taiwan|TW|Asia/Taipei|22.63|120.30|KHH
shanghai|Shanghai|China|CN|Asia/Shanghai|31.23|121.47|PVG,SHA,CST
beijing|Beijing|China|CN|Asia/Shanghai|39.90|116.41|PEK,PKX,Peking
shenzhen|Shenzhen|China|CN|Asia/Shanghai|22.54|114.06|SZX
guangzhou|Guangzhou|China|CN|Asia/Shanghai|23.13|113.26|CAN,Canton
chengdu|Chengdu|China|CN|Asia/Shanghai|30.57|104.07|CTU
hangzhou|Hangzhou|China|CN|Asia/Shanghai|30.27|120.16|HGH
chongqing|Chongqing|China|CN|Asia/Shanghai|29.56|106.55|CKG
urumqi|Urumqi|China|CN|Asia/Urumqi|43.83|87.62|URC,Ürümqi
ulaanbaatar|Ulaanbaatar|Mongolia|MN|Asia/Ulaanbaatar|47.89|106.91|UBN
tokyo|Tokyo|Japan|JP|Asia/Tokyo|35.68|139.77|HND,NRT,JST
osaka|Osaka|Japan|JP|Asia/Tokyo|34.69|135.50|KIX,ITM,JST
sapporo|Sapporo|Japan|JP|Asia/Tokyo|43.06|141.35|CTS
fukuoka|Fukuoka|Japan|JP|Asia/Tokyo|33.59|130.40|FUK
seoul|Seoul|South Korea|KR|Asia/Seoul|37.57|126.98|ICN,GMP,KST
busan|Busan|South Korea|KR|Asia/Seoul|35.18|129.08|PUS,Pusan
pyongyang|Pyongyang|North Korea|KP|Asia/Pyongyang|39.04|125.76|FNJ
sydney|Sydney|Australia|AU|Australia/Sydney|-33.87|151.21|SYD,AEST,AEDT
melbourne|Melbourne|Australia|AU|Australia/Melbourne|-37.81|144.96|MEL,AEST,AEDT
brisbane|Brisbane|Australia|AU|Australia/Brisbane|-27.47|153.03|BNE,AEST
perth|Perth|Australia|AU|Australia/Perth|-31.95|115.86|PER,AWST
adelaide|Adelaide|Australia|AU|Australia/Adelaide|-34.93|138.60|ADL,ACST,ACDT
darwin|Darwin|Australia|AU|Australia/Darwin|-12.46|130.84|DRW,ACST
hobart|Hobart|Australia|AU|Australia/Hobart|-42.88|147.33|HBA,Tasmania
canberra|Canberra|Australia|AU|Australia/Sydney|-35.28|149.13|CBR
eucla|Eucla|Australia|AU|Australia/Eucla|-31.68|128.88|ACWST
lord-howe-island|Lord Howe Island|Australia|AU|Australia/Lord_Howe|-31.56|159.08|LDH,LHST
auckland|Auckland|New Zealand|NZ|Pacific/Auckland|-36.85|174.76|AKL,NZST,NZDT
wellington|Wellington|New Zealand|NZ|Pacific/Auckland|-41.29|174.78|WLG,NZST,NZDT
christchurch|Christchurch|New Zealand|NZ|Pacific/Auckland|-43.53|172.64|CHC
chatham-islands|Waitangi|New Zealand|NZ|Pacific/Chatham|-43.95|-176.56|CHT,Chatham Islands,CHAST,CHADT
suva|Suva|Fiji|FJ|Pacific/Fiji|-18.14|178.44|SUV,FJT
port-moresby|Port Moresby|Papua New Guinea|PG|Pacific/Port_Moresby|-9.44|147.18|POM
hagatna|Hagåtña|Guam|GU|Pacific/Guam|13.48|144.75|GUM,Guam,ChST
noumea|Nouméa|New Caledonia|NC|Pacific/Noumea|-22.28|166.46|NOU,Noumea
honiara|Honiara|Solomon Islands|SB|Pacific/Guadalcanal|-9.43|159.95|HIR
port-vila|Port Vila|Vanuatu|VU|Pacific/Efate|-17.73|168.32|VLI
norfolk-island|Kingston|Norfolk Island|NF|Pacific/Norfolk|-29.05|167.96|NLK,Norfolk
apia|Apia|Samoa|WS|Pacific/Apia|-13.85|-171.75|APW
nukualofa|Nukuʻalofa|Tonga|TO|Pacific/Tongatapu|-21.14|-175.20|TBU,Nukualofa
tarawa|Tarawa|Kiribati|KI|Pacific/Tarawa|1.33|172.98|TRW
kiritimati|Kiritimati|Kiribati|KI|Pacific/Kiritimati|1.87|-157.36|CXI,Christmas Island,LINT
pago-pago|Pago Pago|American Samoa|AS|Pacific/Pago_Pago|-14.28|-170.70|PPG,Samoa,SST
papeete|Papeete|French Polynesia|PF|Pacific/Tahiti|-17.54|-149.57|PPT,Tahiti,TAHT
taiohae|Taiohae|French Polynesia|PF|Pacific/Marquesas|-8.91|-140.10|NHV,Marquesas,MART
rarotonga|Avarua|Cook Islands|CK|Pacific/Rarotonga|-21.21|-159.78|RAR,Rarotonga
alofi|Alofi|Niue|NU|Pacific/Niue|-19.06|-169.92|IUE,Niue
funafuti|Funafuti|Tuvalu|TV|Pacific/Funafuti|-8.52|179.20|FUN
majuro|Majuro|Marshall Islands|MH|Pacific/Majuro|7.09|171.38|MAJ
palikir|Palikir|Micronesia|FM|Pacific/Pohnpei|6.92|158.16|PNI,Pohnpei
koror|Koror|Palau|PW|Pacific/Palau|7.34|134.48|ROR
"""

MAP_DATA_SWIFT_TEMPLATE = '''// Offline Natural Earth 110m land polygon data emitted by scripts/generate-world-clock-data.py.
// Source: Public Domain Natural Earth v5.1.2 (ne_110m_land.geojson), quantized to 0.01 deg.

import CoreGraphics
import Foundation

/// Packed offline land polygons (__RING_COUNT__ rings, __VERTEX_COUNT__ vertices) decoded lazily once on first read.
nonisolated enum WorldClockMapData {
    /// Geographic point in decimal degrees (`lon` in `[-180, 180]`, `lat` in `[-90, 90]`).
    struct Coordinate: Equatable, Hashable, Sendable {
        let lon: Double
        let lat: Double
    }

    private enum Codec {
        static let coordinateScale = 100.0
        static let varintMask = 0x7F
        static let continuationBit = 0x80
        static let varintShiftStep = 7
        static let minimumRingVertices = 3
    }

    /// Decoded Natural Earth 110m land rings in geographic degrees, unpacked once per process.
    static let landPolygons: [[Coordinate]] = decodePolygons()

    /// Builds a `CGPath` containing all land exterior rings and inland sea holes projected into `size`.
    static func makeLandPath(
        in size: CGSize,
        projection: WorldClockProjection = WorldClockProjection()
    ) -> CGPath {
        let path = CGMutablePath()
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else {
            return path
        }
        for ring in landPolygons where ring.count >= Codec.minimumRingVertices {
            let first = projection.point(longitude: ring[0].lon, latitude: ring[0].lat, in: size)
            path.move(to: first)
            for vertex in ring.dropFirst() {
                path.addLine(to: projection.point(longitude: vertex.lon, latitude: vertex.lat, in: size))
            }
            path.closeSubpath()
        }
        return path.copy() ?? path
    }

    private static func decodePolygons() -> [[Coordinate]] {
        let raw = String(
            bytes: UnsafeBufferPointer(start: packedPolygons.utf8Start, count: packedPolygons.utf8CodeUnitCount),
            encoding: .utf8
        ) ?? ""
        guard let bytes = Data(base64Encoded: raw) else { return [] }
        var cursor = bytes.startIndex
        guard let ringCount = readUnsignedVarint(in: bytes, cursor: &cursor) else { return [] }
        var polygons: [[Coordinate]] = []
        polygons.reserveCapacity(ringCount)
        for _ in 0 ..< ringCount {
            guard let vertexCount = readUnsignedVarint(in: bytes, cursor: &cursor) else { break }
            var ring: [Coordinate] = []
            ring.reserveCapacity(vertexCount)
            var lonQ = 0
            var latQ = 0
            for _ in 0 ..< vertexCount {
                guard let dLon = readSignedVarint(in: bytes, cursor: &cursor),
                      let dLat = readSignedVarint(in: bytes, cursor: &cursor)
                else {
                    break
                }
                lonQ += dLon
                latQ += dLat
                ring.append(
                    Coordinate(
                        lon: Double(lonQ) / Codec.coordinateScale,
                        lat: Double(latQ) / Codec.coordinateScale
                    )
                )
            }
            polygons.append(ring)
        }
        return polygons
    }

    private static func readUnsignedVarint(in data: Data, cursor: inout Data.Index) -> Int? {
        var value = 0
        var shift = 0
        while cursor < data.endIndex {
            guard shift < Int.bitWidth else { return nil }
            let byte = Int(data[cursor])
            cursor = data.index(after: cursor)
            value |= (byte & Codec.varintMask) << shift
            if (byte & Codec.continuationBit) == 0 {
                return value
            }
            shift += Codec.varintShiftStep
        }
        return nil
    }

    private static func readSignedVarint(in data: Data, cursor: inout Data.Index) -> Int? {
        guard let unsigned = readUnsignedVarint(in: data, cursor: &cursor) else { return nil }
        let zigzag = UInt(bitPattern: unsigned)
        return Int(zigzag >> 1) ^ -Int(zigzag & 1)
    }

    /// Base64-encoded zigzag delta varints at 0.01 deg resolution; kept as `StaticString` to stay compact.
    private static let packedPolygons: StaticString = """
__PACKED_BODY__
    """
}
'''

CATALOG_SWIFT_TEMPLATE = '''// Offline world clock city catalog and IANA fallback table emitted by scripts/generate-world-clock-data.py.
// Timezone fallback metadata derives from Public Domain tzdb zone.tab.

import CoreGraphics
import Foundation

/// Curated world city entry with geographic coordinates, IANA zone, and search aliases.
nonisolated struct WorldClockCity: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let country: String
    let countryCode: String
    let ianaIdentifier: String
    let latitude: Double
    let longitude: Double
    let searchAliases: [String]
}

/// Offline catalog of __CITY_COUNT__ curated cities and __FALLBACK_COUNT__ IANA zone fallbacks decoded once lazily.
nonisolated enum WorldClockCatalog {
    /// Maximum number of world clock cities persisted in user preferences.
    static let maxSelectedCities = 10

    private enum Codec {
        static let coordinateScale = 100.0
        static let slugMaxLength = 64
        static let cityFieldCount = 8
        static let fallbackFieldCount = 2
        static let sectionMarker = "#IANA"
        static let fieldSeparator: Character = "|"
        static let aliasSeparator: Character = ","
        static let slugHyphen: UInt8 = 0x2D
        static let asciiZero: UInt8 = 0x30
        static let asciiNine: UInt8 = 0x39
        static let asciiLowerA: UInt8 = 0x61
        static let asciiLowerZ: UInt8 = 0x7A
        static let degreesToRadians = Double.pi / 180.0
        static let defaultSearchLimit = 12
        static let minimumFuzzyQueryLength = 2
        static let posixLocale = Locale(identifier: "en_US_POSIX")
        static let abbreviationLocale = Locale(identifier: "en_US")
    }

    private enum Rank {
        static let exactName = 1_000_000
        static let exactAliasOrCode = 900_000
        static let namePrefix = 850_000
        static let nameWordPrefix = 800_000
        static let liveAbbreviationExact = 780_000
        static let aliasPrefix = 740_000
        static let nameSubstring = 650_000
        static let countryExactOrPrefix = 550_000
        static let ianaOrAliasSubstring = 450_000
        static let countrySubstring = 350_000
        static let fuzzyBase = 100_000
        static let fuzzyScale = 10
    }

    private struct SearchEntry: Sendable {
        let city: WorldClockCity
        let index: Int
        let foldedName: String
        let foldedWords: [String]
        let foldedCountry: String
        let foldedCountryCode: String
        let foldedIANA: String
        let foldedAliases: [String]
    }

    private struct Storage: Sendable {
        let cities: [WorldClockCity]
        let byID: [String: WorldClockCity]
        let byIANA: [String: [WorldClockCity]]
        let fallbackByIANA: [String: WorldClockCity]
        let uniqueIANAs: [String]
        let staticAbbrsByIANA: [String: Set<String>]
        let entries: [SearchEntry]

        static func decode(from packed: StaticString) -> Storage {
            let raw = String(
                bytes: UnsafeBufferPointer(start: packed.utf8Start, count: packed.utf8CodeUnitCount),
                encoding: .utf8
            ) ?? ""
            var cities: [WorldClockCity] = []
            var byID: [String: WorldClockCity] = [:]
            var byIANA: [String: [WorldClockCity]] = [:]
            var fallbackByIANA: [String: WorldClockCity] = [:]
            var entries: [SearchEntry] = []
            var seenIANAs: Set<String> = []
            var uniqueIANAs: [String] = []
            var readingFallbacks = false

            for lineSub in raw.split(separator: "\\n") {
                let line = String(lineSub)
                if line == Codec.sectionMarker {
                    readingFallbacks = true
                    continue
                }
                if readingFallbacks {
                    parseFallbackLine(line, cities: cities, into: &fallbackByIANA)
                    continue
                }
                guard let city = parseCityLine(line) else { continue }
                let index = cities.count
                cities.append(city)
                byID[city.id] = city
                byIANA[city.ianaIdentifier, default: []].append(city)
                if seenIANAs.insert(city.ianaIdentifier).inserted {
                    uniqueIANAs.append(city.ianaIdentifier)
                }
                entries.append(makeSearchEntry(city: city, index: index))
            }

            return Storage(
                cities: cities,
                byID: byID,
                byIANA: byIANA,
                fallbackByIANA: fallbackByIANA,
                uniqueIANAs: uniqueIANAs,
                staticAbbrsByIANA: buildStaticAbbreviations(uniqueIANAs: uniqueIANAs),
                entries: entries
            )
        }
    }

    private static let storage = Storage.decode(from: packedCatalog)

    /// All curated cities in deterministic priority order.
    static var allCities: [WorldClockCity] {
        storage.cities
    }

    /// Looks up a curated city by exact lowercase slug identifier.
    static func city(id: String) -> WorldClockCity? {
        storage.byID[id]
    }

    /// True when `id` corresponds to a curated city in the catalog.
    static func contains(id: String) -> Bool {
        storage.byID[id] != nil
    }

    /// Validates lowercase ASCII slug format (`a-z`, `0-9`, `-`, 1...64 chars, no edge or double hyphens).
    static func isValidSlugFormat(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard !bytes.isEmpty, bytes.count <= Codec.slugMaxLength, bytes.first != Codec.slugHyphen, bytes.last != Codec.slugHyphen else { return false }
        var previousHyphen = false
        for byte in bytes {
            let isLower = byte >= Codec.asciiLowerA && byte <= Codec.asciiLowerZ
            let isDigit = byte >= Codec.asciiZero && byte <= Codec.asciiNine
            if byte == Codec.slugHyphen {
                if previousHyphen {
                    return false
                }
                previousHyphen = true
            } else if isLower || isDigit {
                previousHyphen = false
            } else {
                return false
            }
        }
        return true
    }

    /// Returns all curated cities sharing the exact IANA timezone identifier, canonical city first.
    static func cities(inTimeZone identifier: String) -> [WorldClockCity] {
        storage.byIANA[identifier] ?? []
    }

    /// Resolves a guaranteed non-nil home city for `timeZone`, honoring `preferredCityID` only
    /// when it is a valid catalog entry whose IANA identifier matches `timeZone.identifier`.
    static func resolveHomeCity(for timeZone: TimeZone, preferredCityID: String?) -> WorldClockCity {
        if let preferredCityID,
           isValidSlugFormat(preferredCityID),
           let preferred = city(id: preferredCityID),
           preferred.ianaIdentifier == timeZone.identifier
        {
            return preferred
        }
        if let canonical = cities(inTimeZone: timeZone.identifier).first {
            return canonical
        }
        if let fallback = storage.fallbackByIANA[timeZone.identifier] {
            return fallback
        }
        let now = Date()
        let targetOffset = timeZone.secondsFromGMT(for: now)
        return storage.cities.min { lhs, rhs in
            let lhsDelta = abs((TimeZone(identifier: lhs.ianaIdentifier)?.secondsFromGMT(for: now) ?? 0) - targetOffset)
            let rhsDelta = abs((TimeZone(identifier: rhs.ianaIdentifier)?.secondsFromGMT(for: now) ?? 0) - targetOffset)
            return lhsDelta < rhsDelta
        } ?? storage.cities[0]
    }

    /// Searches cities with locale-independent diacritic/case folding across names, countries,
    /// ISO codes, aliases, IANA identifiers, and live timezone abbreviations.
    static func search(_ query: String, limit: Int = Codec.defaultSearchLimit) -> [WorldClockCity] {
        guard limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return Array(storage.cities.prefix(limit))
        }
        let foldedQuery = foldSearchText(trimmed)
        guard !foldedQuery.isEmpty else { return [] }

        let liveAbbrs = liveAbbreviationsByIANA(at: Date())
        let queryBytes = ContiguousArray(foldedQuery.utf8)
        var scored: [(score: Int, index: Int, city: WorldClockCity)] = []

        for entry in storage.entries {
            let abbrs = liveAbbrs[entry.city.ianaIdentifier] ?? []
            let score = exactOrPrefixScore(entry, foldedQuery: foldedQuery, liveAbbrs: abbrs)
                ?? substringOrFuzzyScore(entry, foldedQuery: foldedQuery, queryBytes: queryBytes, liveAbbrs: abbrs)
            if score > 0 {
                scored.append((score, entry.index, entry.city))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.index < rhs.index
        }
        return scored.prefix(limit).map(\\.city)
    }

    /// Returns the closest city whose projected pin lies within `maxDistance` points of `point`.
    static func nearestCity(
        at point: CGPoint,
        in size: CGSize,
        projection: WorldClockProjection = WorldClockProjection(),
        maxDistance: CGFloat = .infinity
    ) -> WorldClockCity? {
        guard size.width > 0, size.height > 0,
              point.x.isFinite, point.y.isFinite,
              maxDistance >= 0
        else {
            return nil
        }
        var bestCity: WorldClockCity?
        var bestDistance = maxDistance
        for city in storage.cities {
            let projected = projection.point(longitude: city.longitude, latitude: city.latitude, in: size)
            let distance = hypot(projected.x - point.x, projected.y - point.y)
            if distance <= bestDistance {
                bestDistance = distance
                bestCity = city
            }
        }
        return bestCity
    }

    /// Returns the geographically closest curated city to `(latitude, longitude)` by great-circle distance.
    static func nearestCity(latitude: Double, longitude: Double) -> WorldClockCity {
        let targetLat = latitude * Codec.degreesToRadians
        let targetLon = longitude * Codec.degreesToRadians
        return storage.cities.min { lhs, rhs in
            sphericalAngle(lat1: targetLat, lon1: targetLon, city: lhs)
                < sphericalAngle(lat1: targetLat, lon1: targetLon, city: rhs)
        } ?? storage.cities[0]
    }

    private static func parseCityLine(_ line: String) -> WorldClockCity? {
        let fields = line.split(separator: Codec.fieldSeparator, omittingEmptySubsequences: false)
        guard fields.count == Codec.cityFieldCount,
              let latQ = Int(fields[5]),
              let lonQ = Int(fields[6])
        else {
            return nil
        }
        let aliases = fields[7].isEmpty ? [] : fields[7].split(separator: Codec.aliasSeparator).map(String.init)
        return WorldClockCity(
            id: String(fields[0]),
            name: String(fields[1]),
            country: String(fields[2]),
            countryCode: String(fields[3]),
            ianaIdentifier: String(fields[4]),
            latitude: Double(latQ) / Codec.coordinateScale,
            longitude: Double(lonQ) / Codec.coordinateScale,
            searchAliases: aliases
        )
    }

    private static func parseFallbackLine(
        _ line: String,
        cities: [WorldClockCity],
        into map: inout [String: WorldClockCity]
    ) {
        let fields = line.split(separator: Codec.fieldSeparator, omittingEmptySubsequences: false)
        guard fields.count == Codec.fallbackFieldCount,
              let index = Int(fields[1]),
              cities.indices.contains(index)
        else {
            return
        }
        map[String(fields[0])] = cities[index]
    }

    private static func makeSearchEntry(city: WorldClockCity, index: Int) -> SearchEntry {
        let foldedName = foldSearchText(city.name)
        let foldedWords = foldedName.split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
        let foldedIANA = foldSearchText(city.ianaIdentifier.replacingOccurrences(of: "_", with: " "))
        return SearchEntry(
            city: city,
            index: index,
            foldedName: foldedName,
            foldedWords: foldedWords,
            foldedCountry: foldSearchText(city.country),
            foldedCountryCode: foldSearchText(city.countryCode),
            foldedIANA: foldedIANA,
            foldedAliases: city.searchAliases.map(foldSearchText)
        )
    }

    private static func buildStaticAbbreviations(uniqueIANAs: [String]) -> [String: Set<String>] {
        var map: [String: Set<String>] = [:]
        map.reserveCapacity(uniqueIANAs.count)
        for identifier in uniqueIANAs {
            guard let tz = TimeZone(identifier: identifier) else { continue }
            var tokens: Set<String> = []
            for raw in [
                tz.localizedName(for: .shortStandard, locale: Codec.abbreviationLocale),
                tz.localizedName(for: .shortDaylightSaving, locale: Codec.abbreviationLocale),
                tz.localizedName(for: .shortGeneric, locale: Codec.abbreviationLocale),
            ] {
                insertAbbreviationToken(raw, into: &tokens)
            }
            map[identifier] = tokens
        }
        for (abbr, target) in TimeZone.abbreviationDictionary {
            let resolved = TimeZone(identifier: target)?.identifier ?? target
            let folded = foldSearchText(abbr)
            map[target, default: []].insert(folded)
            map[resolved, default: []].insert(folded)
        }
        return map
    }

    private static func liveAbbreviationsByIANA(at date: Date) -> [String: Set<String>] {
        var map = storage.staticAbbrsByIANA
        for identifier in storage.uniqueIANAs {
            guard let tz = TimeZone(identifier: identifier) else { continue }
            var tokens = map[identifier] ?? []
            insertAbbreviationToken(tz.abbreviation(for: date), into: &tokens)
            map[identifier] = tokens
        }
        return map
    }

    private static func insertAbbreviationToken(_ raw: String?, into tokens: inout Set<String>) {
        guard let raw, !raw.isEmpty else { return }
        let folded = foldSearchText(raw)
        tokens.insert(folded)
        if folded.hasPrefix("gmt+") || folded.hasPrefix("gmt-") {
            tokens.insert("utc" + folded.dropFirst(3))
        }
    }

    private static func exactOrPrefixScore(
        _ entry: SearchEntry,
        foldedQuery: String,
        liveAbbrs: Set<String>
    ) -> Int? {
        if entry.foldedName == foldedQuery {
            return Rank.exactName
        }
        if entry.foldedAliases.contains(foldedQuery) || entry.foldedCountryCode == foldedQuery {
            return Rank.exactAliasOrCode
        }
        if entry.foldedName.hasPrefix(foldedQuery) {
            return Rank.namePrefix
        }
        if entry.foldedWords.contains(where: { $0.hasPrefix(foldedQuery) }) {
            return Rank.nameWordPrefix
        }
        if liveAbbrs.contains(foldedQuery) {
            return Rank.liveAbbreviationExact
        }
        if entry.foldedAliases.contains(where: { $0.hasPrefix(foldedQuery) }) {
            return Rank.aliasPrefix
        }
        return nil
    }

    private static func substringOrFuzzyScore(
        _ entry: SearchEntry,
        foldedQuery: String,
        queryBytes: ContiguousArray<UInt8>,
        liveAbbrs: Set<String>
    ) -> Int {
        if entry.foldedName.contains(foldedQuery) {
            return Rank.nameSubstring
        }
        if entry.foldedCountry == foldedQuery || entry.foldedCountry.hasPrefix(foldedQuery) {
            return Rank.countryExactOrPrefix
        }
        if entry.foldedIANA.contains(foldedQuery)
            || entry.foldedAliases.contains(where: { $0.contains(foldedQuery) })
            || liveAbbrs.contains(where: { $0.hasPrefix(foldedQuery) })
        {
            return Rank.ianaOrAliasSubstring
        }
        if entry.foldedCountry.contains(foldedQuery) {
            return Rank.countrySubstring
        }
        guard foldedQuery.count >= Codec.minimumFuzzyQueryLength else { return 0 }
        let nameBytes = ContiguousArray(entry.foldedName.utf8)
        let fuzzy = FuzzyMatcher.matchWithIndicesUTF8(queryBytes: queryBytes, candidateBytes: nameBytes)
        return fuzzy.score > 0 ? Rank.fuzzyBase + fuzzy.score / Rank.fuzzyScale : 0
    }

    private static func foldSearchText(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Codec.posixLocale)
            .replacingOccurrences(of: "\\u{0131}", with: "i")
            .replacingOccurrences(of: "\\u{0142}", with: "l")
            .replacingOccurrences(of: "\\u{00F8}", with: "o")
            .replacingOccurrences(of: "\\u{0111}", with: "d")
    }

    private static func sphericalAngle(lat1: Double, lon1: Double, city: WorldClockCity) -> Double {
        let lat2 = city.latitude * Codec.degreesToRadians
        let lon2 = city.longitude * Codec.degreesToRadians
        let dLat = lat2 - lat1
        let dLon = lon2 - lon1
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * asin(min(1, sqrt(h)))
    }

    /// Pipe-delimited city rows followed by `#IANA` fallback rows, decoded once lazily into `storage`.
    private static let packedCatalog: StaticString = """
__PACKED_CATALOG__
    """
}
'''


@dataclass(frozen=True, slots=True)
class CityRecord:
    """Validated curated world clock city ready for Swift catalog packing."""

    id: str
    name: str
    country: str
    country_code: str
    iana: str
    lat: float
    lon: float
    aliases: str


@dataclass(frozen=True, slots=True)
class ZoneTabEntry:
    """Parsed tzdb zone.tab record providing country code and coordinates."""

    country_code: str
    lat: float
    lon: float
    iana: str


def _zigzag(value: int) -> int:
    return (value << 1) ^ (value >> 63)


def _append_uvarint(buffer: bytearray, value: int) -> None:
    while value >= 0x80:
        buffer.append((value & 0x7F) | 0x80)
        value >>= 7
    buffer.append(value)


def _fetch_natural_earth_bytes(url: str) -> bytes:
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme.lower() != "https":
        raise ValueError(f"refusing non-HTTPS Natural Earth URL: {url}")
    request = urllib.request.Request(
        url,
        headers={"User-Agent": "SweetMX-WorldClock-Generator/1.0"},
    )
    context = ssl.create_default_context()
    try:
        with urllib.request.urlopen(
            request, timeout=FETCH_TIMEOUT_SECONDS, context=context
        ) as response:
            payload = response.read(MAX_GEOJSON_BYTES + 1)
    except (OSError, urllib.error.URLError) as exc:
        raise RuntimeError(f"failed downloading {url}: {exc}") from exc
    if len(payload) > MAX_GEOJSON_BYTES:
        raise ValueError(f"downloaded payload exceeds {MAX_GEOJSON_BYTES} bytes")
    digest = hashlib.sha256(payload).hexdigest()
    if digest != NATURAL_EARTH_SHA256:
        raise ValueError(
            f"SHA-256 mismatch: expected {NATURAL_EARTH_SHA256}, got {digest}"
        )
    return payload


def _read_local_geojson(path: Path) -> bytes:
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"refusing missing or symlinked GeoJSON path: {path}")
    data = path.read_bytes()
    if len(data) > MAX_GEOJSON_BYTES:
        raise ValueError(f"GeoJSON exceeds {MAX_GEOJSON_BYTES} bytes: {path}")
    return data


def _quantize_ring(raw_ring: list[list[float]]) -> list[tuple[int, int]]:
    points = (
        raw_ring[:-1] if len(raw_ring) > 1 and raw_ring[0] == raw_ring[-1] else raw_ring
    )
    quantized: list[tuple[int, int]] = []
    for coord in points:
        lon = max(-180.0, min(180.0, float(coord[0])))
        lat = max(-90.0, min(90.0, float(coord[1])))
        item = (round(lon * COORD_SCALE), round(lat * COORD_SCALE))
        if not quantized or item != quantized[-1]:
            quantized.append(item)
    if len(quantized) > 1 and quantized[-1] == quantized[0]:
        quantized.pop()
    return quantized


def _extract_land_rings(geojson_bytes: bytes) -> list[list[tuple[int, int]]]:
    doc = json.loads(geojson_bytes.decode("utf-8"))
    features = doc.get("features")
    if not isinstance(features, list) or not features:
        raise ValueError("GeoJSON contains no features")
    rings: list[list[tuple[int, int]]] = []
    for feature in features:
        geom = feature.get("geometry") or {}
        gtype = geom.get("type")
        coords = geom.get("coordinates") or []
        polygons = (
            [coords]
            if gtype == "Polygon"
            else coords
            if gtype == "MultiPolygon"
            else []
        )
        for polygon in polygons:
            for raw_ring in polygon:
                ring = _quantize_ring(raw_ring)
                if len(ring) >= 3:
                    rings.append(ring)
    if not rings:
        raise ValueError("GeoJSON produced no valid polygon rings")
    return rings


def _encode_rings_base64(rings: list[list[tuple[int, int]]]) -> str:
    buffer = bytearray()
    _append_uvarint(buffer, len(rings))
    for ring in rings:
        _append_uvarint(buffer, len(ring))
        prev_lon = 0
        prev_lat = 0
        for lon_q, lat_q in ring:
            _append_uvarint(buffer, _zigzag(lon_q - prev_lon))
            _append_uvarint(buffer, _zigzag(lat_q - prev_lat))
            prev_lon = lon_q
            prev_lat = lat_q
    return base64.b64encode(bytes(buffer)).decode("ascii")


def _parse_iso6709(coord: str) -> tuple[float, float]:
    match = ISO6709_RE.match(coord)
    if not match:
        raise ValueError(f"invalid ISO 6709 coordinate in zone.tab: {coord}")
    lat_sign = 1.0 if match.group(1) == "+" else -1.0
    lat_deg = int(match.group(2))
    lat_min = int(match.group(3))
    lat_sec = int(match.group(4) or 0)
    lon_sign = 1.0 if match.group(5) == "+" else -1.0
    lon_deg = int(match.group(6))
    lon_min = int(match.group(7))
    lon_sec = int(match.group(8) or 0)
    lat = lat_sign * (lat_deg + lat_min / 60.0 + lat_sec / 3600.0)
    lon = lon_sign * (lon_deg + lon_min / 60.0 + lon_sec / 3600.0)
    return lat, lon


def _load_zone_tab(zone_tab_path: Path) -> list[ZoneTabEntry]:
    if not zone_tab_path.is_file():
        raise ValueError(f"zone.tab not found: {zone_tab_path}")
    entries: list[ZoneTabEntry] = []
    for raw_line in zone_tab_path.read_text(encoding="utf-8").splitlines():
        if not raw_line or raw_line.startswith("#"):
            continue
        cols = raw_line.split("\t")
        if len(cols) < 3:
            continue
        lat, lon = _parse_iso6709(cols[1])
        entries.append(
            ZoneTabEntry(country_code=cols[0], lat=lat, lon=lon, iana=cols[2])
        )
    return entries


def _validate_cities() -> list[CityRecord]:
    seen_ids: set[str] = set()
    cities: list[CityRecord] = []
    forbidden = set('"\\\n\r')
    for raw_line in CURATED_CITY_TABLE.strip().splitlines():
        parts = raw_line.split("|")
        if len(parts) != 8:
            raise ValueError(f"malformed city table row: {raw_line}")
        cid, name, country, cc, iana, lat_s, lon_s, aliases = parts
        lat, lon = float(lat_s), float(lon_s)
        if len(cid) > MAX_SLUG_LENGTH or not SLUG_RE.match(cid):
            raise ValueError(f"invalid city slug: {cid}")
        if cid in seen_ids:
            raise ValueError(f"duplicate city slug: {cid}")
        seen_ids.add(cid)
        if any(any(ch in forbidden for ch in val) for val in parts):
            raise ValueError(f"forbidden quote/escape character in city {cid}")
        if len(cc) != 2 or not cc.isalpha() or not cc.isupper():
            raise ValueError(f"invalid ISO alpha-2 code on {cid}: {cc}")
        if not (-90.0 <= lat <= 90.0 and -180.0 <= lon <= 180.0):
            raise ValueError(f"out-of-range coordinates on {cid}: ({lat}, {lon})")
        zoneinfo.ZoneInfo(iana)
        cities.append(CityRecord(cid, name, country, cc, iana, lat, lon, aliases))
    return cities


def _haversine_km(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    r_km = 6371.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2.0 * r_km * math.asin(min(1.0, math.sqrt(a)))


def _offset_pair(iana: str) -> tuple[int, int]:
    tz = zoneinfo.ZoneInfo(iana)
    jan = datetime.datetime(2026, 1, 15, 12, 0, tzinfo=datetime.UTC)
    jul = datetime.datetime(2026, 7, 15, 12, 0, tzinfo=datetime.UTC)
    return int(tz.utcoffset(jan).total_seconds()), int(
        tz.utcoffset(jul).total_seconds()
    )


def _pick_best_fallback_city(
    iana: str,
    zone_entry: ZoneTabEntry | None,
    cities: list[CityRecord],
    canonical_by_iana: dict[str, int],
) -> int:
    if iana in canonical_by_iana:
        return canonical_by_iana[iana]
    target_offsets = _offset_pair(iana)
    city_offsets = [_offset_pair(c.iana) for c in cities]

    def score(idx: int) -> tuple[int, int, int, int, float, int]:
        city = cities[idx]
        c_off = city_offsets[idx]
        exact_pair = 0 if c_off == target_offsets else 1
        exact_winter = 0 if c_off[0] == target_offsets[0] else 1
        std_diff = abs(c_off[0] - target_offsets[0]) + abs(c_off[1] - target_offsets[1])
        same_country = (
            0 if (zone_entry and city.country_code == zone_entry.country_code) else 1
        )
        dist = (
            _haversine_km(zone_entry.lat, zone_entry.lon, city.lat, city.lon)
            if zone_entry
            else 0.0
        )
        return (exact_pair, exact_winter, std_diff, same_country, dist, idx)

    return min(range(len(cities)), key=score)


def _build_iana_fallbacks(
    cities: list[CityRecord], zone_entries: list[ZoneTabEntry]
) -> list[tuple[str, int]]:
    canonical_by_iana: dict[str, int] = {}
    for idx, city in enumerate(cities):
        canonical_by_iana.setdefault(city.iana, idx)

    by_iana = {entry.iana: entry for entry in zone_entries}
    all_zones = sorted(set(by_iana) | set(LEGACY_TIMEZONE_LINKS))
    fallbacks: list[tuple[str, int]] = []
    for iana in all_zones:
        if iana in canonical_by_iana:
            continue
        link_target = LEGACY_TIMEZONE_LINKS.get(iana)
        if link_target and link_target in canonical_by_iana:
            fallbacks.append((iana, canonical_by_iana[link_target]))
            continue
        resolved_target = link_target or iana
        city_idx = _pick_best_fallback_city(
            resolved_target, by_iana.get(resolved_target), cities, canonical_by_iana
        )
        fallbacks.append((iana, city_idx))
    return fallbacks


def _render_map_data_swift(b64_payload: str, ring_count: int, vertex_count: int) -> str:
    wrapped = [
        b64_payload[idx : idx + BASE64_WRAP_COLS]
        for idx in range(0, len(b64_payload), BASE64_WRAP_COLS)
    ]
    body = "\\\n".join(f"    {line}" for line in wrapped)
    return (
        MAP_DATA_SWIFT_TEMPLATE.replace("__RING_COUNT__", str(ring_count))
        .replace("__VERTEX_COUNT__", str(vertex_count))
        .replace("__PACKED_BODY__", body)
    )


def _pack_catalog_payload(
    cities: list[CityRecord], fallbacks: list[tuple[str, int]]
) -> str:
    lines: list[str] = []
    for c in cities:
        lat_q = round(c.lat * COORD_SCALE)
        lon_q = round(c.lon * COORD_SCALE)
        lines.append(
            f"{c.id}|{c.name}|{c.country}|{c.country_code}|{c.iana}|{lat_q}|{lon_q}|{c.aliases}"
        )
    lines.append("#IANA")
    for iana, city_idx in fallbacks:
        lines.append(f"{iana}|{city_idx}")
    return "\n".join(lines)


def _render_catalog_swift(
    cities: list[CityRecord], fallbacks: list[tuple[str, int]]
) -> str:
    payload = _pack_catalog_payload(cities, fallbacks)
    indented = "\n".join(f"    {line}" for line in payload.splitlines())
    return (
        CATALOG_SWIFT_TEMPLATE.replace("__CITY_COUNT__", str(len(cities)))
        .replace("__FALLBACK_COUNT__", str(len(fallbacks)))
        .replace("__PACKED_CATALOG__", indented)
    )


def _parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Generate WorldClockMapData.swift and WorldClockCityCatalog.swift."
    )
    source_group = parser.add_mutually_exclusive_group(required=True)
    source_group.add_argument(
        "--fetch",
        action="store_true",
        help="Download pinned Natural Earth 110m v5.1.2 GeoJSON over HTTPS and verify SHA-256.",
    )
    source_group.add_argument(
        "--land-geojson",
        type=Path,
        help="Path to a local Natural Earth ne_110m_land.geojson file.",
    )
    parser.add_argument(
        "--zone-tab",
        type=Path,
        default=DEFAULT_ZONE_TAB,
        help="Path to zone.tab (default: /usr/share/zoneinfo/zone.tab).",
    )
    return parser.parse_args(argv)


def _write_atomic(target: Path, content: str) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_suffix(".swift.tmp")
    tmp.write_text(content, encoding="utf-8")
    os.replace(tmp, target)


def main(argv: list[str]) -> int:
    args = _parse_args(argv)
    repo_root = Path(__file__).resolve().parent.parent
    out_dir = repo_root / "Sources" / "SweetMX" / "WorldClock"
    try:
        geojson_bytes = (
            _fetch_natural_earth_bytes(NATURAL_EARTH_URL)
            if args.fetch
            else _read_local_geojson(args.land_geojson)
        )
        rings = _extract_land_rings(geojson_bytes)
        b64_payload = _encode_rings_base64(rings)
        vertex_count = sum(len(ring) for ring in rings)
        cities = _validate_cities()
        zone_entries = _load_zone_tab(args.zone_tab)
        fallbacks = _build_iana_fallbacks(cities, zone_entries)

        map_swift = _render_map_data_swift(b64_payload, len(rings), vertex_count)
        catalog_swift = _render_catalog_swift(cities, fallbacks)
        _write_atomic(out_dir / "WorldClockMapData.swift", map_swift)
        _write_atomic(out_dir / "WorldClockCityCatalog.swift", catalog_swift)
    except (OSError, ValueError, RuntimeError, json.JSONDecodeError) as exc:
        print(f"generate-world-clock-data: {exc}", file=sys.stderr)
        return 1
    print(
        f"Generated WorldClockMapData.swift ({len(b64_payload)} B packed, {len(rings)} rings) "
        f"and WorldClockCityCatalog.swift ({len(cities)} cities, {len(fallbacks)} IANA fallbacks)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
