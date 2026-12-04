import React from 'react';
import { Document, Page, Text, View, Image, StyleSheet } from '@react-pdf/renderer';
import { getSecureMediaUrl } from '../utils/secureMedia';

export interface ReportSessionRow {
  guard_name: string;
  route_name: string;
  start_hm: string;
  end_hm: string;
  status: string;
}

export interface ReportPhotoCard {
  label: string;
  img1?: string;
  img1Label?: string;
  img2?: string;
  img2Label?: string;
}

export interface ReportRouteSection {
  routeIndex: number;
  routeName: string;
  expectedCount: number;
  capturedCount: number;
  mapDataUri?: string | null;
  photos: ReportPhotoCard[];
}

export interface ReportIncidentRow {
  case_number: string;
  time_hm: string;
  priority: string;
  title: string;
  description: string;
  reported_by: string;
  status: string;
  photo_url?: string;
}

export interface StructuredReportPayload {
  title: string;
  siteName: string;
  dateLabel: string;
  kpis: {
    guardsActive: number;
    runsCompleted: number;
    runsTotal: number;
    scansTotal: number;
    incidentsTotal: number;
  };
  sessions: ReportSessionRow[];
  routes: ReportRouteSection[];
  incidents: ReportIncidentRow[];
}

interface PatrolReportPDFProps {
  data: StructuredReportPayload;
  clientLogoUri?: string | null;
  appLogoUri?: string | null;
  spandanLogoUri?: string | null;
}

const styles = StyleSheet.create({
  page: {
    paddingTop: 28,
    paddingBottom: 52,
    paddingHorizontal: 28,
    backgroundColor: '#ffffff',
    fontFamily: 'Helvetica',
  },
  headerBanner: {
    backgroundColor: '#0f172a',
    borderRadius: 8,
    padding: 12,
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    borderBottom: '3pt solid #0284c7',
    marginBottom: 12,
  },
  logoBox: {
    width: 48,
    height: 44,
    backgroundColor: '#ffffff',
    borderRadius: 5,
    padding: 3,
    alignItems: 'center',
    justifyContent: 'center',
  },
  logoImg: {
    width: '100%',
    height: '100%',
    objectFit: 'contain',
  },
  headerCenter: {
    flex: 1,
    paddingHorizontal: 10,
  },
  headerTag: {
    fontSize: 7.5,
    fontWeight: 'bold',
    color: '#38bdf8',
    textTransform: 'uppercase',
    letterSpacing: 1,
  },
  headerTitle: {
    fontSize: 13,
    fontWeight: 'bold',
    color: '#ffffff',
    marginTop: 2,
  },
  headerSub: {
    fontSize: 8,
    color: '#cbd5e1',
    marginTop: 3,
  },
  kpiRow: {
    flexDirection: 'row',
    gap: 8,
    marginBottom: 14,
  },
  kpiCard: {
    flex: 1,
    backgroundColor: '#f8fafc',
    border: '1pt solid #e2e8f0',
    borderRadius: 6,
    padding: 8,
    alignItems: 'center',
  },
  kpiLabel: {
    fontSize: 7,
    fontWeight: 'bold',
    color: '#64748b',
    textTransform: 'uppercase',
  },
  kpiVal: {
    fontSize: 16,
    fontWeight: 'bold',
    color: '#0f172a',
    marginTop: 2,
  },
  sectionHeading: {
    fontSize: 10.5,
    fontWeight: 'bold',
    color: '#0f172a',
    borderLeft: '3pt solid #0284c7',
    paddingLeft: 6,
    marginTop: 10,
    marginBottom: 6,
  },
  table: {
    border: '1pt solid #cbd5e1',
    borderRadius: 4,
    marginBottom: 12,
    overflow: 'hidden',
  },
  tHead: {
    flexDirection: 'row',
    backgroundColor: '#f1f5f9',
    borderBottom: '1pt solid #cbd5e1',
    paddingVertical: 5,
    paddingHorizontal: 6,
  },
  tRow: {
    flexDirection: 'row',
    borderBottom: '0.5pt solid #e2e8f0',
    paddingVertical: 5,
    paddingHorizontal: 6,
  },
  tRowAlt: {
    backgroundColor: '#f8fafc',
  },
  thText: {
    fontSize: 7.5,
    fontWeight: 'bold',
    color: '#475569',
    textTransform: 'uppercase',
  },
  tdText: {
    fontSize: 8,
    color: '#1e293b',
  },
  routeBox: {
    border: '1pt solid #cbd5e1',
    borderRadius: 6,
    padding: 8,
    marginBottom: 12,
    backgroundColor: '#ffffff',
  },
  routeMeta: {
    fontSize: 8,
    color: '#475569',
    marginBottom: 6,
  },
  routeMapImg: {
    width: '100%',
    height: 185,
    objectFit: 'cover',
    borderRadius: 5,
    border: '1pt solid #cbd5e1',
    marginBottom: 8,
  },
  photoGrid: {
    flexDirection: 'row',
    flexWrap: 'wrap',
    gap: 6,
  },
  photoCard: {
    width: '32%',
    border: '1pt solid #cbd5e1',
    borderRadius: 5,
    padding: 5,
    backgroundColor: '#f8fafc',
  },
  photoCardTitle: {
    fontSize: 7,
    fontWeight: 'bold',
    color: '#0f172a',
    marginBottom: 4,
  },
  photoPairRow: {
    flexDirection: 'row',
    gap: 4,
  },
  photoSlot: {
    flex: 1,
    alignItems: 'center',
  },
  proofImg: {
    width: '100%',
    height: 54,
    objectFit: 'cover',
    borderRadius: 3,
    backgroundColor: '#e2e8f0',
  },
  proofPlaceholder: {
    width: '100%',
    height: 54,
    borderRadius: 3,
    backgroundColor: '#e2e8f0',
    alignItems: 'center',
    justifyContent: 'center',
  },
  proofLabelBlue: {
    fontSize: 6.5,
    fontWeight: 'bold',
    color: '#2563eb',
    marginTop: 2,
  },
  proofLabelGreen: {
    fontSize: 6.5,
    fontWeight: 'bold',
    color: '#059669',
    marginTop: 2,
  },
  footer: {
    position: 'absolute',
    bottom: 14,
    left: 28,
    right: 28,
    borderTop: '1pt solid #cbd5e1',
    paddingTop: 5,
    flexDirection: 'row',
    justifyContent: 'space-between',
    alignItems: 'center',
  },
  footerLeft: {
    fontSize: 7.5,
    color: '#475569',
  },
  spandanFooterLogo: {
    width: 68,
    height: 24,
    objectFit: 'contain',
  },
});

export const PatrolReportPDF: React.FC<PatrolReportPDFProps> = ({
  data,
  clientLogoUri,
  appLogoUri,
  spandanLogoUri,
}) => {
  const incidentPhotos = data.incidents.filter((i) => i.photo_url);

  return (
    <Document>
      <Page size="A4" style={styles.page}>
        {/* TOP HEADER: Top-Left Grasim Logo | Center Title | Top-Right Rakshak App Logo */}
        <View style={styles.headerBanner}>
          {clientLogoUri ? (
            <View style={styles.logoBox}>
              <Image src={clientLogoUri} style={styles.logoImg} />
            </View>
          ) : null}
          <View style={styles.headerCenter}>
            <Text style={styles.headerTag}>Enterprise Security &amp; Patrol Digest</Text>
            <Text style={styles.headerTitle}>{data.title}</Text>
            <Text style={styles.headerSub}>
              Site: {data.siteName}  |  Period: {data.dateLabel}
            </Text>
          </View>
          {appLogoUri ? (
            <View style={styles.logoBox}>
              <Image src={appLogoUri} style={styles.logoImg} />
            </View>
          ) : null}
        </View>

        {/* KPI SUMMARY CARDS */}
        <View style={styles.kpiRow}>
          <View style={styles.kpiCard}>
            <Text style={styles.kpiLabel}>Guards Active</Text>
            <Text style={styles.kpiVal}>{data.kpis.guardsActive}</Text>
          </View>
          <View style={styles.kpiCard}>
            <Text style={styles.kpiLabel}>Patrol Runs</Text>
            <Text style={[styles.kpiVal, { color: '#16a34a' }]}>
              {data.kpis.runsCompleted} / {data.kpis.runsTotal}
            </Text>
          </View>
          <View style={styles.kpiCard}>
            <Text style={styles.kpiLabel}>QR Scans</Text>
            <Text style={[styles.kpiVal, { color: '#2563eb' }]}>{data.kpis.scansTotal}</Text>
          </View>
          <View style={styles.kpiCard}>
            <Text style={styles.kpiLabel}>Incidents</Text>
            <Text style={[styles.kpiVal, { color: data.kpis.incidentsTotal > 0 ? '#dc2626' : '#16a34a' }]}>
              {data.kpis.incidentsTotal}
            </Text>
          </View>
        </View>

        {/* 1. SHIFT & PATROL EXECUTION SUMMARY (COMPLETED, ENDED_EARLY, ACTIVE) */}
        <Text style={styles.sectionHeading}>Shift &amp; Patrol Execution Summary</Text>
        <View style={styles.table}>
          <View style={styles.tHead}>
            <Text style={[styles.thText, { width: '28%' }]}>Guard</Text>
            <Text style={[styles.thText, { width: '32%' }]}>Route</Text>
            <Text style={[styles.thText, { width: '22%' }]}>Start – End</Text>
            <Text style={[styles.thText, { width: '18%' }]}>Status</Text>
          </View>
          {data.sessions.length === 0 ? (
            <View style={styles.tRow}>
              <Text style={[styles.tdText, { color: '#64748b' }]}>No patrol sessions logged in this window.</Text>
            </View>
          ) : (
            data.sessions.map((s, idx) => (
              <View key={idx} style={[styles.tRow, idx % 2 === 1 ? styles.tRowAlt : {}]} wrap={false}>
                <Text style={[styles.tdText, { width: '28%', fontWeight: 'bold' }]}>{s.guard_name}</Text>
                <Text style={[styles.tdText, { width: '32%' }]}>{s.route_name}</Text>
                <Text style={[styles.tdText, { width: '22%' }]}>{s.start_hm} – {s.end_hm}</Text>
                <Text
                  style={[
                    styles.tdText,
                    {
                      width: '18%',
                      fontWeight: 'bold',
                      color: s.status === 'COMPLETED' ? '#15803d' : s.status === 'ENDED_EARLY' ? '#b45309' : '#0284c7',
                    },
                  ]}
                >
                  {s.status}
                </Text>
              </View>
            ))
          )}
        </View>

        {/* 2. ROUTE-BY-ROUTE MAPS & CHECKPOINT PHOTOS (1st Route, 2nd Route, 3rd Route...) */}
        {data.routes.map((rt) => (
          <View key={rt.routeIndex} style={styles.routeBox}>
            <Text style={[styles.sectionHeading, { marginTop: 0 }]}>
              Route #{rt.routeIndex}: {rt.routeName} — GPS Map &amp; Checkpoint Photos
            </Text>
            <Text style={styles.routeMeta}>
              Expected Checkpoints: {rt.expectedCount}   |   Guard Captures: {rt.capturedCount}
            </Text>
            {rt.mapDataUri ? <Image src={rt.mapDataUri} style={styles.routeMapImg} /> : null}
            {rt.photos.length > 0 ? (
              <View style={styles.photoGrid}>
                {rt.photos.map((p, pIdx) => {
                  const sUrl = p.img1?.startsWith('data:image/') ? p.img1 : getSecureMediaUrl(p.img1);
                  const lUrl = p.img2?.startsWith('data:image/') ? p.img2 : getSecureMediaUrl(p.img2);
                  return (
                    <View key={pIdx} style={styles.photoCard} wrap={false}>
                      <Text style={styles.photoCardTitle}>{p.label}</Text>
                      <View style={styles.photoPairRow}>
                        <View style={styles.photoSlot}>
                          {sUrl ? (
                            <Image src={sUrl} style={styles.proofImg} />
                          ) : (
                            <View style={styles.proofPlaceholder}>
                              <Text style={{ fontSize: 6, color: '#64748b' }}>No Selfie</Text>
                            </View>
                          )}
                          <Text style={styles.proofLabelBlue}>1. Guard Selfie</Text>
                        </View>
                        <View style={styles.photoSlot}>
                          {lUrl ? (
                            <Image src={lUrl} style={styles.proofImg} />
                          ) : (
                            <View style={styles.proofPlaceholder}>
                              <Text style={{ fontSize: 6, color: '#64748b' }}>No Photo</Text>
                            </View>
                          )}
                          <Text style={styles.proofLabelGreen}>2. Location Proof</Text>
                        </View>
                      </View>
                    </View>
                  );
                })}
              </View>
            ) : (
              <Text style={{ fontSize: 7.5, color: '#64748b' }}>No checkpoint photos recorded for this route.</Text>
            )}
          </View>
        ))}

        {/* 3. INCIDENTS & EXCEPTIONS REPORTED TABLE */}
        <Text style={styles.sectionHeading}>Incidents &amp; Exceptions Reported ({data.incidents.length})</Text>
        <View style={[styles.table, { borderColor: '#fed7aa' }]}>
          <View style={[styles.tHead, { backgroundColor: '#fff7ed' }]}>
            <Text style={[styles.thText, { width: '14%', color: '#9a3412' }]}>Case #</Text>
            <Text style={[styles.thText, { width: '10%', color: '#9a3412' }]}>Time</Text>
            <Text style={[styles.thText, { width: '8%', color: '#9a3412' }]}>Pri</Text>
            <Text style={[styles.thText, { width: '40%', color: '#9a3412' }]}>Title &amp; Description</Text>
            <Text style={[styles.thText, { width: '18%', color: '#9a3412' }]}>Reported By</Text>
            <Text style={[styles.thText, { width: '10%', color: '#9a3412' }]}>Status</Text>
          </View>
          {data.incidents.length === 0 ? (
            <View style={styles.tRow}>
              <Text style={[styles.tdText, { color: '#16a34a', fontWeight: 'bold' }]}>
                No incidents reported during this period.
              </Text>
            </View>
          ) : (
            data.incidents.map((inc, idx) => (
              <View key={idx} style={styles.tRow} wrap={false}>
                <Text style={[styles.tdText, { width: '14%', fontWeight: 'bold', color: '#c2410c' }]}>{inc.case_number}</Text>
                <Text style={[styles.tdText, { width: '10%' }]}>{inc.time_hm}</Text>
                <Text style={[styles.tdText, { width: '8%', fontWeight: 'bold' }]}>{inc.priority}</Text>
                <View style={{ width: '40%', paddingRight: 4 }}>
                  <Text style={[styles.tdText, { fontWeight: 'bold' }]}>{inc.title}</Text>
                  {inc.description ? <Text style={{ fontSize: 7, color: '#64748b', marginTop: 1 }}>{inc.description}</Text> : null}
                </View>
                <Text style={[styles.tdText, { width: '18%' }]}>{inc.reported_by}</Text>
                <Text style={[styles.tdText, { width: '10%' }]}>{inc.status}</Text>
              </View>
            ))
          )}
        </View>

        {/* 4. INCIDENT EVIDENCE PHOTOGRAPHS */}
        {incidentPhotos.length > 0 ? (
          <View style={[styles.routeBox, { borderColor: '#fed7aa', backgroundColor: '#fffaf5' }]}>
            <Text style={[styles.sectionHeading, { marginTop: 0, borderLeftColor: '#ea580c', color: '#9a3412' }]}>
              Incident Evidence Photographs ({incidentPhotos.length})
            </Text>
            <View style={styles.photoGrid}>
              {incidentPhotos.map((inc, idx) => {
                const incImgUrl = inc.photo_url?.startsWith('data:image/') ? inc.photo_url : getSecureMediaUrl(inc.photo_url);
                return (
                  <View key={idx} style={[styles.photoCard, { borderColor: '#fed7aa' }]} wrap={false}>
                    <Text style={styles.photoCardTitle}>
                      {inc.case_number}: {inc.title}
                    </Text>
                    {incImgUrl ? <Image src={incImgUrl} style={[styles.proofImg, { height: 74 }]} /> : null}
                    <Text style={[styles.proofLabelBlue, { color: '#c2410c' }]}>
                      Priority: {inc.priority} • {inc.reported_by}
                    </Text>
                  </View>
                );
              })}
            </View>
          </View>
        ) : null}

        {/* BOTTOM FOOTER: Page Numbers on Left, Spandan IT Logo at BOTTOM-RIGHT Corner */}
        <View style={styles.footer} fixed>
          <Text
            style={styles.footerLeft}
            render={({ pageNumber, totalPages }) =>
              `Rakshak Security Patrol  •  Page ${pageNumber} of ${totalPages}  •  https://spandanitperipherals.github.io/`
            }
          />
          {spandanLogoUri ? <Image src={spandanLogoUri} style={styles.spandanFooterLogo} /> : null}
        </View>
      </Page>
    </Document>
  );
};

export default PatrolReportPDF;
