targetScope = 'resourceGroup'

param location string
param tags object

resource loadTest 'Microsoft.LoadTestService/loadTests@2022-12-01' = {
  name: 'lt-contosouniversity-dev-wus3'
  location: location
  properties: {
    description: 'Contoso University nonproduction QA and Staging performance validation.'
  }
  tags: tags
}

output loadTestId string = loadTest.id
