# names: compare the independent native and foreign-backed relations.

GET http://{{host}}/native_a%C3%A7%C3%A3o?select=%22Identificador%22,%22nome%20%C3%A9%22,%22Pre%C3%A7o.R$%22&%22Identificador%22=lte.4&order=%22Identificador%22
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/fixture_a%C3%A7%C3%A3o?select=%22Identificador%22,%22nome%20%C3%A9%22,%22Pre%C3%A7o.R$%22&%22Identificador%22=lte.4&order=%22Identificador%22
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}

GET http://{{host}}/native_a%C3%A7%C3%A3o?select=chave:%22Identificador%22,nome:%22nome%20%C3%A9%22&%22Identificador%22=eq.1
Authorization: Bearer {{token_all}}

HTTP 200
[Captures]
reference: body

GET http://{{host}}/fixture_a%C3%A7%C3%A3o?select=chave:%22Identificador%22,nome:%22nome%20%C3%A9%22&%22Identificador%22=eq.1
Authorization: Bearer {{token_all}}

HTTP 200
[Asserts]
body == {{reference}}
